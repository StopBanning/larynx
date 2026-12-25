#import <AVFAudio/AVFAudio.h>

NS_ASSUME_NONNULL_BEGIN

/// The microphone's sound in the pieces the hardware makes (about 10 ms), instead of the 100 ms lumps a tap delivers.
/// `node` goes behind the engine's input node. Its block runs on the audio thread, which must never wait: it only copies
/// into memory set aside beforehand, and `deliver` gets the pieces on a queue of the pipe's own, in order.
@interface LarynxMicPipe : NSObject
@property (nonatomic, readonly) AVAudioSinkNode *node;
/// Pieces that found no room (the reader was more than 10 s behind).
@property (nonatomic, readonly) uint64_t dropped;
/// `format` is the input node's own (float, one buffer per channel); nil for any other.
- (nullable instancetype)initWithFormat:(AVAudioFormat *)format
                                deliver:(void (^)(AVAudioPCMBuffer *piece, uint64_t hostTime))deliver NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
/// What the node's block does with each piece; the tests call it in place of a microphone.
- (void)push:(const AudioBufferList *)audio frames:(uint32_t)frames hostTime:(uint64_t)hostTime;
/// Returns once every piece pushed so far has been delivered. Never from `deliver`.
- (void)drain;
/// Nothing is delivered after this returns. Never from `deliver`.
- (void)close;
@end

NS_ASSUME_NONNULL_END
