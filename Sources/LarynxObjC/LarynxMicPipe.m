#import "LarynxMicPipe.h"
#import <mach/mach_time.h>
#import <stdatomic.h>

enum { kSlotFrames = 512 };

typedef struct { uint32_t frames; uint64_t hostTime; } Slot;

/// One writer (the audio thread), one reader (the pipe's queue).
typedef struct {
    uint32_t channels, slots;
    double ticksPerFrame;
    Slot *slot;
    float *audio;  // slots x channels x kSlotFrames
    _Atomic uint64_t written, read, dropped;
} Ring;

static void ringPush(Ring *r, const AudioBufferList *list, uint32_t frames, uint64_t hostTime) {
    if (list->mNumberBuffers < r->channels) return;
    for (uint32_t done = 0; done < frames;) {
        uint32_t n = MIN(frames - done, (uint32_t)kSlotFrames);
        uint64_t w = atomic_load_explicit(&r->written, memory_order_relaxed);
        if (w - atomic_load_explicit(&r->read, memory_order_acquire) >= r->slots) {
            atomic_fetch_add_explicit(&r->dropped, 1, memory_order_relaxed);
            return;
        }
        uint32_t at = (uint32_t)(w % r->slots);
        for (uint32_t c = 0; c < r->channels; c++) {
            const float *from = (const float *)list->mBuffers[c].mData;
            float *to = r->audio + ((size_t)at * r->channels + c) * kSlotFrames;
            if (from) memcpy(to, from + done, n * sizeof(float)); else memset(to, 0, n * sizeof(float));
        }
        r->slot[at] = (Slot){ n, hostTime ? hostTime + (uint64_t)(done * r->ticksPerFrame) : 0 };
        atomic_store_explicit(&r->written, w + 1, memory_order_release);
        done += n;
    }
}

/// Frees the ring once neither the pipe nor the node's block can use it.
@interface LarynxRingOwner : NSObject { @public Ring *ring; } @end
@implementation LarynxRingOwner
- (void)dealloc { if (ring) { free(ring->slot); free(ring->audio); free(ring); } }
@end

@implementation LarynxMicPipe {
    LarynxRingOwner *_owner;
    Ring *_ring;
    AVAudioFormat *_format;
    dispatch_queue_t _queue;
    dispatch_source_t _wake;
    void (^_deliver)(AVAudioPCMBuffer *, uint64_t);
}

- (nullable instancetype)initWithFormat:(AVAudioFormat *)format deliver:(void (^)(AVAudioPCMBuffer *, uint64_t))deliver {
    if (!(self = [super init])) return nil;
    if (format.commonFormat != AVAudioPCMFormatFloat32 || format.isInterleaved || format.channelCount == 0 || format.sampleRate <= 0) return nil;
    _format = format;
    _deliver = [deliver copy];
    Ring *ring = calloc(1, sizeof(Ring));
    ring->channels = format.channelCount;
    ring->slots = (uint32_t)(format.sampleRate * 10 / kSlotFrames) + 1;
    mach_timebase_info_data_t base;
    mach_timebase_info(&base);
    ring->ticksPerFrame = 1e9 / format.sampleRate * base.denom / base.numer;
    ring->slot = calloc(ring->slots, sizeof(Slot));
    ring->audio = calloc((size_t)ring->slots * ring->channels * kSlotFrames, sizeof(float));
    LarynxRingOwner *owner = [LarynxRingOwner new];
    owner->ring = ring;
    _owner = owner;
    _ring = ring;
    _queue = dispatch_queue_create("larynx.microphone", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    dispatch_source_t wake = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_ADD, 0, 0, _queue);
    _wake = wake;
    __weak LarynxMicPipe *weak = self;
    dispatch_source_set_event_handler(wake, ^{ [weak empty]; });
    dispatch_activate(wake);
    _node = [[AVAudioSinkNode alloc] initWithReceiverBlock:^OSStatus(const AudioTimeStamp *when, AVAudioFrameCount frames, const AudioBufferList *audio) {
        (void)owner;  // held so the ring outlives the node
        ringPush(ring, audio, frames, (when->mFlags & kAudioTimeStampHostTimeValid) ? when->mHostTime : 0);
        dispatch_source_merge_data(wake, 1);
        return noErr;
    }];
    return self;
}

- (void)dealloc {
    if (_wake) dispatch_source_cancel(_wake);
}

- (uint64_t)dropped { return atomic_load(&_ring->dropped); }

- (void)push:(const AudioBufferList *)audio frames:(uint32_t)frames hostTime:(uint64_t)hostTime {
    ringPush(_ring, audio, frames, hostTime);
    dispatch_source_merge_data(_wake, 1);
}

- (void)drain { dispatch_sync(_queue, ^{ [self empty]; }); }

- (void)close { dispatch_sync(_queue, ^{ self->_deliver = nil; }); }

/// On the queue: hands over every slot waiting, one at a time. Joined into large pieces, the converter that comes next
/// would hold back the last 16 ms or so.
- (void)empty {
    Ring *r = _ring;
    uint64_t to = atomic_load_explicit(&r->written, memory_order_acquire);
    for (uint64_t i = atomic_load_explicit(&r->read, memory_order_relaxed); i < to; i++) {
        uint32_t at = (uint32_t)(i % r->slots), n = r->slot[at].frames;
        uint64_t hostTime = r->slot[at].hostTime;
        AVAudioPCMBuffer *piece = _deliver ? [[AVAudioPCMBuffer alloc] initWithPCMFormat:_format frameCapacity:n] : nil;
        for (uint32_t c = 0; piece && c < r->channels; c++)
            memcpy(piece.floatChannelData[c], r->audio + ((size_t)at * r->channels + c) * kSlotFrames, n * sizeof(float));
        piece.frameLength = n;
        atomic_store_explicit(&r->read, i + 1, memory_order_release);
        if (piece) _deliver(piece, hostTime);
    }
}
@end
