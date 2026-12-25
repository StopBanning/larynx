//! Results from the speech worker, handed to whoever asked for them.
//!
//! One worker answers everybody: a dictation being finished, the next one already being spoken, a meeting being
//! transcribed. Its answers come back through one channel, so whoever reads it can meet somebody else's: those are
//! kept for them, for as long as they are still there to ask.

use std::sync::mpsc::{Receiver, RecvTimeoutError, TryRecvError};
use std::sync::{Arc, Weak};
use std::time::Duration;

/// Who an answer is for. While the ticket exists, its answers are kept.
pub struct Ticket {
    pub id: u64,
    _here: Arc<()>,
}

pub struct Mailbox<T> {
    from: Receiver<(u64, T)>,
    aside: Vec<(u64, T)>,
    waiting: Vec<(u64, Weak<()>)>,
    last: u64,
}

impl<T> Mailbox<T> {
    pub fn new(from: Receiver<(u64, T)>) -> Self {
        Mailbox { from, aside: Vec::new(), waiting: Vec::new(), last: 0 }
    }

    pub fn ticket(&mut self) -> Ticket {
        self.waiting.retain(|(_, w)| w.strong_count() > 0);
        let waiting = &self.waiting;
        self.aside.retain(|(id, _)| waiting.iter().any(|(w, _)| w == id));
        self.last += 1;
        let here = Arc::new(());
        self.waiting.push((self.last, Arc::downgrade(&here)));
        Ticket { id: self.last, _here: here }
    }

    fn put_aside(&mut self, id: u64, answer: T) {
        if self.waiting.iter().any(|(w, here)| *w == id && here.strong_count() > 0) {
            self.aside.push((id, answer));
        }
    }

    /// The next answer for this ticket, if one is here.
    pub fn try_take(&mut self, ticket: &Ticket) -> Result<T, TryRecvError> {
        if let Some(i) = self.aside.iter().position(|(id, _)| *id == ticket.id) {
            return Ok(self.aside.remove(i).1);
        }
        loop {
            let (id, answer) = self.from.try_recv()?;
            if id == ticket.id {
                return Ok(answer);
            }
            self.put_aside(id, answer);
        }
    }

    /// Waits for the next answer for this ticket; `patience` is how long the worker may stay silent.
    pub fn take(&mut self, ticket: &Ticket, patience: Duration) -> Result<T, RecvTimeoutError> {
        if let Ok(answer) = self.try_take(ticket) {
            return Ok(answer);
        }
        loop {
            let (id, answer) = self.from.recv_timeout(patience)?;
            if id == ticket.id {
                return Ok(answer);
            }
            self.put_aside(id, answer);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc::channel;

    #[test]
    fn answers_for_somebody_else_are_kept_for_them() {
        let (tx, rx) = channel();
        let mut box_ = Mailbox::new(rx);
        let (first, second) = (box_.ticket(), box_.ticket());
        for (id, word) in [(second.id, "two-a"), (first.id, "one"), (second.id, "two-b")] {
            tx.send((id, word)).unwrap();
        }
        // The first dictation is being finished while the second is already being spoken.
        assert_eq!(box_.take(&first, Duration::from_millis(50)), Ok("one"));
        assert_eq!(box_.try_take(&second), Ok("two-a"));
        assert_eq!(box_.take(&second, Duration::from_millis(50)), Ok("two-b"));
        assert_eq!(box_.try_take(&first), Err(TryRecvError::Empty));
    }

    #[test]
    fn answers_for_a_cancelled_dictation_are_dropped() {
        let (tx, rx) = channel();
        let mut box_ = Mailbox::new(rx);
        let (gone, here) = (box_.ticket(), box_.ticket());
        tx.send((gone.id, 1)).unwrap();
        assert!(box_.try_take(&here).is_err());
        assert_eq!(box_.aside.len(), 1); // still there to ask for it
        let id = gone.id;
        drop(gone);
        tx.send((id, 2)).unwrap();
        assert!(box_.try_take(&here).is_err());
        assert_eq!(box_.aside.len(), 1);
        let _next = box_.ticket();
        assert!(box_.aside.is_empty());
    }

    #[test]
    fn a_silent_worker_is_given_up_on() {
        let (_tx, rx) = channel::<(u64, ())>();
        let mut box_ = Mailbox::new(rx);
        let t = box_.ticket();
        assert_eq!(box_.take(&t, Duration::from_millis(10)), Err(RecvTimeoutError::Timeout));
    }
}
