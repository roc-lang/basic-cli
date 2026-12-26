//! Serialized, cancellable native standard I/O. No Roc allocations or standard
//! library stream locks cross the worker boundary.
use std::collections::VecDeque;
use std::io;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Condvar, Mutex, MutexGuard, OnceLock, PoisonError, Weak};
use std::time::{Duration, Instant};

#[cfg(unix)]
#[path = "native_stdio/unix.rs"]
mod sys;
#[cfg(windows)]
#[path = "native_stdio/windows.rs"]
mod sys;

const TICK: Duration = Duration::from_millis(10);
const CHUNK: usize = 16_384;
/// The size of the native reads that read to the end of input. Others take no
/// more than `CHUNK`, since a child process may read what they leave.
const TO_END_CHUNK: usize = 64 * 1024;
/// How long a read of input that is ready may take. It returns at once unless
/// another process that shares standard input was faster.
const READY_GRACE: Duration = Duration::from_millis(100);

#[derive(Clone, Copy, Debug)]
pub enum Stream {
    Stdout,
    Stderr,
}

#[derive(Default)]
struct OwnedRequests {
    cancelled: AtomicBool,
    requests: Mutex<Vec<Weak<Request>>>,
}

#[derive(Clone, Default)]
pub struct Owner(Arc<OwnedRequests>);

impl Owner {
    pub fn is_cancelled(&self) -> bool {
        self.0.cancelled.load(Ordering::Acquire)
    }
    fn track(&self, request: &Arc<Request>) {
        let mut requests = self.0.requests.lock().unwrap();
        requests.retain(|request| request.strong_count() != 0);
        requests.push(Arc::downgrade(request));
        if self.0.cancelled.load(Ordering::Acquire) {
            request.cancel();
        }
    }

    /// Cancel every queued or active forwarding request owned by one child.
    pub fn cancel(&self) {
        self.0.cancelled.store(true, Ordering::Release);
        for request in self.requests() {
            request.cancel();
        }
    }

    fn requests(&self) -> Vec<Arc<Request>> {
        self.0
            .requests
            .lock()
            .unwrap()
            .iter()
            .filter_map(Weak::upgrade)
            .collect()
    }

    pub async fn cancel_and_wait(&self) {
        self.0.cancelled.store(true, Ordering::Release);
        loop {
            let requests = self.requests();
            for request in &requests {
                request.cancel();
            }
            if requests.iter().all(|request| request.done()) {
                return;
            }
            tokio::time::sleep(TICK).await;
        }
    }
}

enum Operation {
    Write(Vec<u8>),
    /// One native read of standard input of at most this many bytes.
    Read(usize),
}

/// What a read of standard input asks for.
#[derive(Clone, Copy)]
pub enum Read {
    Chunk,
    Line,
    ToEnd,
}

/// What a read of standard input found.
#[derive(Debug, PartialEq, Eq)]
pub enum Found {
    Bytes(Vec<u8>),
    EndOfInput,
    /// The time the caller gave has passed. Nothing was consumed.
    NotReady,
}

/// Whether a native read of standard input would return at once.
enum Readiness {
    Ready,
    NotReady,
    /// Only a read can tell, and stopping that read can lose input: a Windows
    /// console drops the line being typed. So the read is left running for the
    /// next call to collect.
    #[cfg_attr(unix, allow(dead_code))]
    Unknown,
}

enum Response {
    Written,
    /// What a native read returned. Nothing is the end of input.
    Read(Vec<u8>),
}

#[derive(Clone, Copy)]
enum Phase {
    Queued,
    Active(usize),
    Done,
}

struct State {
    phase: Phase,
    operation: Option<Operation>,
    result: Option<io::Result<Response>>,
}

struct Request {
    cancelled: AtomicBool,
    state: Mutex<State>,
    changed: Condvar,
}

fn interrupted() -> io::Error {
    io::Error::from(io::ErrorKind::Interrupted)
}

impl Request {
    fn new(operation: Operation) -> Arc<Self> {
        Arc::new(Self {
            cancelled: AtomicBool::new(false),
            state: Mutex::new(State {
                phase: Phase::Queued,
                operation: Some(operation),
                result: None,
            }),
            changed: Condvar::new(),
        })
    }

    fn cancel(&self) {
        self.cancelled.store(true, Ordering::Release);
        let mut state = self.state.lock().unwrap();
        match state.phase {
            Phase::Queued => {
                // A queued request can acknowledge cancellation without waiting
                // for an unrelated blocked request ahead of it.
                state.operation.take();
                state.result = Some(Err(interrupted()));
                state.phase = Phase::Done;
                self.changed.notify_all();
            }
            Phase::Active(thread) => {
                // Hold the phase lock so a late wake cannot cancel a subsequent
                // native operation on the same dedicated thread.
                sys::cancel(thread);
            }
            Phase::Done => {}
        }
    }

    fn done(&self) -> bool {
        matches!(self.state.lock().unwrap().phase, Phase::Done)
    }

    fn wait(&self) -> io::Result<Response> {
        loop {
            if let Some(result) = self.wait_until(None) {
                return result;
            }
        }
    }

    /// The result, or `None` if there is none by `until`. A pending signal
    /// cancels the request.
    fn wait_until(&self, until: Option<Instant>) -> Option<io::Result<Response>> {
        loop {
            if crate::signals::is_pending() {
                self.cancel();
            }
            let mut state = self.state.lock().unwrap();
            if let Some(result) = state.result.take() {
                return Some(result);
            }
            let wait = match until {
                Some(until) => until.saturating_duration_since(Instant::now()).min(TICK),
                None => TICK,
            };
            if wait.is_zero() {
                return None;
            }
            state = self.changed.wait_timeout(state, wait).unwrap().0;
            drop(state);
        }
    }

    /// Cancel and wait for the worker to be done. The result stays in place.
    fn stop(&self) {
        loop {
            self.cancel();
            let state = self.state.lock().unwrap();
            if matches!(state.phase, Phase::Done) {
                return;
            }
            drop(self.changed.wait_timeout(state, TICK).unwrap());
        }
    }

    fn was_interrupted(&self) -> bool {
        matches!(
            &self.state.lock().unwrap().result,
            Some(Err(error)) if error.kind() == io::ErrorKind::Interrupted
        )
    }

    fn finish(&self, result: io::Result<Response>) {
        let mut state = self.state.lock().unwrap();
        state.result = Some(result);
        state.phase = Phase::Done;
        self.changed.notify_all();
    }
}

struct Backend {
    input: mpsc::Sender<Arc<Request>>,
    stdout: mpsc::Sender<Arc<Request>>,
    stderr: mpsc::Sender<Arc<Request>>,
}

type StoredError = (io::ErrorKind, String);

fn backend() -> io::Result<&'static Backend> {
    static BACKEND: OnceLock<Result<Backend, StoredError>> = OnceLock::new();
    match BACKEND.get_or_init(|| {
        sys::prepare().map_err(|error| (error.kind(), error.to_string()))?;
        let result = (|| {
            Ok(Backend {
                input: worker(None)?,
                stdout: worker(Some(Stream::Stdout))?,
                stderr: worker(Some(Stream::Stderr))?,
            })
        })();
        if result.is_err() {
            sys::rollback();
        }
        result.map_err(|error: io::Error| (error.kind(), error.to_string()))
    }) {
        Ok(backend) => Ok(backend),
        Err((kind, message)) => Err(io::Error::new(*kind, message.clone())),
    }
}

/// Set up the native wake mechanism before signal catching is committed.
pub fn prepare() -> io::Result<()> {
    backend().map(|_| ())
}

fn worker(stream: Option<Stream>) -> io::Result<mpsc::Sender<Arc<Request>>> {
    let (sender, receiver) = mpsc::channel::<Arc<Request>>();
    let (started, startup) = mpsc::sync_channel(1);
    std::thread::Builder::new()
        .name(format!(
            "roc-native-{}",
            match stream {
                None => "stdin",
                Some(Stream::Stdout) => "stdout",
                Some(Stream::Stderr) => "stderr",
            }
        ))
        .spawn(move || {
            let thread = match sys::thread() {
                Ok(thread) => {
                    let _ = started.send(Ok(()));
                    thread
                }
                Err(error) => {
                    let _ = started.send(Err(error));
                    return;
                }
            };
            let mut input: sys::Input = Default::default();
            let mut output = sys::Output::default();
            for request in receiver {
                let operation = {
                    let mut state = request.state.lock().unwrap();
                    if matches!(state.phase, Phase::Done) {
                        continue;
                    }
                    state.phase = Phase::Active(thread);
                    state.operation.take().unwrap()
                };
                let result = match operation {
                    Operation::Write(bytes) => {
                        write_request(&mut output, stream.unwrap(), &bytes, &request.cancelled)
                            .map(|()| Response::Written)
                    }
                    Operation::Read(size) => {
                        read_request(&mut input, size, &request.cancelled).map(Response::Read)
                    }
                };
                request.finish(result);
            }
        })?;
    startup
        .recv()
        .map_err(|_| io::Error::other("native I/O worker did not start"))??;
    Ok(sender)
}

fn write_request(
    output: &mut sys::Output,
    stream: Stream,
    bytes: &[u8],
    cancelled: &AtomicBool,
) -> io::Result<()> {
    let mut offset = 0;
    while offset < bytes.len() {
        if cancelled.load(Ordering::Acquire) {
            output.cancel();
            return Err(interrupted());
        }
        let end = bytes.len().min(offset + CHUNK);
        match output.write(stream, &bytes[offset..end], cancelled) {
            Ok(0) => return Err(io::ErrorKind::WriteZero.into()),
            Ok(written) => offset += written,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        }
    }
    if cancelled.load(Ordering::Acquire) {
        output.cancel();
        Err(interrupted())
    } else {
        Ok(())
    }
}

fn read_request(
    input: &mut sys::Input,
    size: usize,
    cancelled: &AtomicBool,
) -> io::Result<Vec<u8>> {
    let mut bytes = vec![0; size];
    loop {
        if cancelled.load(Ordering::Acquire) {
            return Err(interrupted());
        }
        match input.read(&mut bytes, cancelled) {
            Ok(0) if cancelled.load(Ordering::Acquire) => return Err(interrupted()),
            Ok(count) => {
                bytes.truncate(count);
                return Ok(bytes);
            }
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        }
    }
}

/// Standard input as the app reads it: every read shares this buffer.
struct Input {
    buffer: VecDeque<u8>,
    /// A native read whose result has not been collected. Between two calls it
    /// is either done or was left running (see `Readiness::Unknown`).
    native: Option<Arc<Request>>,
}

static INPUT: Mutex<Input> = Mutex::new(Input::new());

fn input() -> MutexGuard<'static, Input> {
    INPUT.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Input {
    const fn new() -> Self {
        Self {
            buffer: VecDeque::new(),
            native: None,
        }
    }

    /// Read until `kind` is satisfied, or until `until` if there is one.
    /// Whatever arrived stays in the buffer unless it is returned.
    fn read(&mut self, kind: Read, until: Option<Instant>) -> io::Result<Found> {
        let size = match kind {
            Read::ToEnd => TO_END_CHUNK,
            Read::Chunk | Read::Line => CHUNK,
        };
        loop {
            if crate::signals::is_pending() {
                return Err(interrupted());
            }
            if let Some(count) = self.available(kind) {
                return Ok(Found::Bytes(self.take(count, kind)));
            }
            // A read that is still here was left running, and may stay so.
            let (native, keep, limit) = match (self.native.take(), until) {
                (Some(native), until) => (native, true, until),
                (None, None) => (submit(Operation::Read(size), None)?, false, None),
                (None, Some(until)) => {
                    let (keep, grace) = match wait_readable(until)? {
                        Readiness::NotReady => return Ok(Found::NotReady),
                        Readiness::Ready => (false, READY_GRACE),
                        // Time for the worker to find what was typed earlier.
                        Readiness::Unknown => (true, TICK),
                    };
                    let native = submit(Operation::Read(size), None)?;
                    (native, keep, Some(until.max(Instant::now() + grace)))
                }
            };
            let Some(result) = native.wait_until(limit) else {
                self.native = Some(native);
                if !keep {
                    self.stop_native_read();
                    if self.native.is_some() {
                        // It finished before it could be stopped.
                        continue;
                    }
                }
                return Ok(Found::NotReady);
            };
            match result? {
                Response::Read(bytes) if !bytes.is_empty() => self.buffer.extend(bytes),
                Response::Read(_) => {
                    // An interruption wins over the end of input, which the
                    // next read finds again.
                    if crate::signals::is_pending() {
                        return Err(interrupted());
                    }
                    return Ok(if self.buffer.is_empty() && !matches!(kind, Read::ToEnd) {
                        Found::EndOfInput
                    } else {
                        Found::Bytes(self.take(self.buffer.len(), kind))
                    });
                }
                Response::Written => unreachable!("a read was submitted"),
            }
        }
    }

    /// How many buffered bytes satisfy `kind` without another native read.
    fn available(&self, kind: Read) -> Option<usize> {
        match kind {
            Read::Chunk if !self.buffer.is_empty() => Some(self.buffer.len().min(CHUNK)),
            Read::Line => self
                .buffer
                .iter()
                .position(|&byte| byte == b'\n')
                .map(|position| position + 1),
            _ => None,
        }
    }

    fn take(&mut self, count: usize, kind: Read) -> Vec<u8> {
        let mut bytes: Vec<_> = self.buffer.drain(..count).collect();
        if matches!(kind, Read::Line) && bytes.last() == Some(&b'\n') {
            bytes.pop();
            if bytes.last() == Some(&b'\r') {
                bytes.pop();
            }
        }
        bytes
    }

    /// Stop a native read that was left running. What it had already read is
    /// kept for the next call.
    fn stop_native_read(&mut self) {
        if let Some(native) = self.native.take() {
            native.stop();
            if !native.was_interrupted() {
                self.native = Some(native);
            }
        }
    }
}

/// Wait until standard input can be read, or until `until`.
fn wait_readable(until: Instant) -> io::Result<Readiness> {
    loop {
        if crate::signals::is_pending() {
            return Err(interrupted());
        }
        let left = until.saturating_duration_since(Instant::now());
        match sys::input_readiness(left.min(TICK))? {
            Readiness::NotReady if !left.is_zero() => {}
            readiness => return Ok(readiness),
        }
    }
}

fn submit(operation: Operation, stream: Option<Stream>) -> io::Result<Arc<Request>> {
    if crate::signals::is_pending() {
        return Err(interrupted());
    }
    let backend = backend()?;
    let sender = match stream {
        None => &backend.input,
        Some(Stream::Stdout) => &backend.stdout,
        Some(Stream::Stderr) => &backend.stderr,
    };
    let request = Request::new(operation);
    sender
        .send(request.clone())
        .map_err(|_| io::Error::other("native I/O worker stopped"))?;
    Ok(request)
}

pub fn line(stream: Stream, bytes: &[u8]) -> io::Result<()> {
    if crate::signals::is_pending() {
        return Err(interrupted());
    }
    let mut bytes = bytes.to_vec();
    bytes.push(b'\n');
    submit(Operation::Write(bytes), Some(stream))?
        .wait()
        .map(|_| ())
}

pub fn write(stream: Stream, bytes: &[u8]) -> io::Result<()> {
    if crate::signals::is_pending() {
        return Err(interrupted());
    }
    submit(Operation::Write(bytes.to_vec()), Some(stream))?
        .wait()
        .map(|_| ())
}

/// Read standard input, giving up at `until` if there is one.
pub fn read(kind: Read, until: Option<Instant>) -> io::Result<Found> {
    input().read(kind, until)
}

/// Leave standard input alone until the app's next read, because a child
/// process is about to share it or its mode is about to change.
pub fn stop_reading() {
    input().stop_native_read();
}

/// Forwarding ignores application pending signals. Its child owns cancellation.
pub async fn forward(stream: Stream, bytes: Vec<u8>, owner: &Owner) -> io::Result<()> {
    let backend = backend()?;
    let sender = match stream {
        Stream::Stdout => &backend.stdout,
        Stream::Stderr => &backend.stderr,
    };
    let request = Request::new(Operation::Write(bytes));
    owner.track(&request);
    sender
        .send(request.clone())
        .map_err(|_| io::Error::other("native I/O worker stopped"))?;
    loop {
        if owner.is_cancelled() {
            request.cancel();
        }
        if let Some(result) = request.state.lock().unwrap().result.take() {
            return result.map(|_| ());
        }
        tokio::time::sleep(TICK).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, Read as _, Write as _};
    use std::process::{Command, Stdio};

    #[test]
    fn queued_cancellation_does_not_wait_for_the_worker() {
        let request = Request::new(Operation::Write(vec![1; 1024]));
        request.cancel();
        assert!(request.done());
        assert!(request.state.lock().unwrap().operation.is_none());
        assert_eq!(
            request.wait().err().unwrap().kind(),
            io::ErrorKind::Interrupted
        );
    }

    #[test]
    fn a_cancelled_owner_rejects_new_requests() {
        let owner = Owner::default();
        owner.cancel();
        let request = Request::new(Operation::Write(vec![1]));
        owner.track(&request);
        assert!(request.done());
    }

    #[test]
    fn input_left_running_is_collected_by_a_later_read() {
        let mut input = Input::new();
        input.buffer.extend(b"part");
        // A native read in progress, as after `NotReady` in a Windows console.
        let native = Request::new(Operation::Read(CHUNK));
        input.native = Some(native.clone());
        let soon = || Some(Instant::now() + Duration::from_millis(20));
        assert_eq!(input.read(Read::Line, soon()).unwrap(), Found::NotReady);
        assert_eq!(
            input.read(Read::Line, Some(Instant::now())).unwrap(),
            Found::NotReady
        );
        // Bytes that are buffered are found although the read goes on.
        assert_eq!(
            input.read(Read::Chunk, soon()).unwrap(),
            Found::Bytes(b"part".to_vec())
        );
        assert!(!native.done());
        native.finish(Ok(Response::Read(b"one\r\ntwo\nrest".to_vec())));
        for line in [&b"one"[..], b"two"] {
            assert_eq!(
                input.read(Read::Line, Some(Instant::now())).unwrap(),
                Found::Bytes(line.to_vec())
            );
        }
        assert_eq!(input.buffer, b"rest");
    }

    #[test]
    fn a_pending_signal_wins_over_buffered_input() {
        struct Reset;
        impl Drop for Reset {
            fn drop(&mut self) {
                crate::signals::set_test_pending(false);
            }
        }
        let mut input = Input::new();
        input.buffer.extend(b"line\n");
        let reset = Reset;
        crate::signals::set_test_pending(true);
        for until in [None, Some(Instant::now())] {
            assert_eq!(
                input.read(Read::Line, until).unwrap_err().kind(),
                io::ErrorKind::Interrupted
            );
        }
        drop(reset);
        assert_eq!(
            input.read(Read::Line, None).unwrap(),
            Found::Bytes(b"line".to_vec())
        );
    }

    #[test]
    fn stopping_a_read_keeps_what_it_had_read() {
        let mut input = Input::new();
        let native = Request::new(Operation::Read(CHUNK));
        native.finish(Ok(Response::Read(b"typed\n".to_vec())));
        input.native = Some(native);
        input.stop_native_read();
        assert_eq!(
            input.read(Read::Line, Some(Instant::now())).unwrap(),
            Found::Bytes(b"typed".to_vec())
        );
        // One that has read nothing is given up.
        input.native = Some(Request::new(Operation::Read(CHUNK)));
        input.stop_native_read();
        assert!(input.native.is_none());
    }

    // This test is also the isolated child used below. Isolation prevents its
    // actual standard handles or signal disposition affecting other Rust tests.
    #[test]
    fn native_io_helper() {
        let Ok(mode) = std::env::var("BASIC_CLI_NATIVE_IO_TEST") else {
            return;
        };
        // Catching SIGUSR2 before native I/O initializes must leave cancellation
        // functional and must not turn private worker wakes into application events.
        #[cfg(unix)]
        crate::signals::catch(crate::signals::USER2).unwrap();
        if mode == "input" {
            use super::Read::Line;
            // Each wait gives up while the parent holds back the rest of the line.
            for _ in 0..3 {
                let started = Instant::now();
                let until = started + Duration::from_millis(50);
                assert_eq!(read(Line, Some(until)).unwrap(), Found::NotReady);
                assert!(Instant::now() >= until);
            }
            // Cancel a native read that is under way.
            let mut shared = input();
            let native = submit(Operation::Read(CHUNK), None).unwrap();
            std::thread::sleep(TICK);
            shared.native = Some(native);
            shared.stop_native_read();
            drop(shared);
            eprintln!("native cancellation acknowledged");
            assert_eq!(read(Line, None).unwrap(), Found::Bytes(b"partial".to_vec()));
            assert_eq!(read(Line, None).unwrap(), Found::EndOfInput);
            let soon = Some(Instant::now() + Duration::from_secs(5));
            assert_eq!(read(Line, soon).unwrap(), Found::EndOfInput);
            assert_eq!(crate::signals::poll(), 0);
            return;
        }
        let stream = if mode == "stderr" {
            Stream::Stderr
        } else {
            Stream::Stdout
        };
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .unwrap();
        runtime.block_on(async {
            let owner = Owner::default();
            let stop = owner.clone();
            tokio::spawn(async move {
                tokio::time::sleep(Duration::from_millis(100)).await;
                stop.cancel();
            });
            let result = forward(stream, vec![0xa5; 4 * 1024 * 1024], &owner).await;
            assert_eq!(result.unwrap_err().kind(), io::ErrorKind::Interrupted);
            owner.cancel_and_wait().await;
        });
        match stream {
            Stream::Stdout => eprintln!("native cancellation acknowledged"),
            Stream::Stderr => println!("native cancellation acknowledged"),
        }
        let mut ready = [0];
        std::io::stdin().read_exact(&mut ready).unwrap();
        write(stream, b"recovered\n").unwrap();
        assert_eq!(crate::signals::poll(), 0);
    }

    fn child(mode: &str) -> std::process::Child {
        Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "native_stdio::tests::native_io_helper",
                "--nocapture",
            ])
            .env("BASIC_CLI_NATIVE_IO_TEST", mode)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap()
    }

    fn acknowledgement(input: impl io::Read + Send + 'static) -> mpsc::Receiver<()> {
        let (sender, receiver) = mpsc::channel();
        std::thread::spawn(move || {
            for line in io::BufReader::new(input).lines() {
                if line.unwrap().contains("native cancellation acknowledged") {
                    let _ = sender.send(());
                    // Keep the control pipe open through the child test harness's
                    // final report; dropping it here gives that report EPIPE.
                }
            }
        });
        receiver
    }

    #[test]
    fn blocked_native_output_stops_and_both_workers_are_reusable() {
        for mode in ["stdout", "stderr"] {
            let mut child = child(mode);
            let mut target: Box<dyn io::Read>;
            let acknowledgement = if mode == "stdout" {
                target = Box::new(child.stdout.take().unwrap());
                acknowledgement(child.stderr.take().unwrap())
            } else {
                target = Box::new(child.stderr.take().unwrap());
                acknowledgement(child.stdout.take().unwrap())
            };
            if acknowledgement
                .recv_timeout(Duration::from_secs(5))
                .is_err()
            {
                let _ = child.kill();
                let _ = child.wait();
                panic!("native output did not acknowledge cancellation");
            }
            child.stdin.take().unwrap().write_all(b"x").unwrap();
            let mut bytes = Vec::new();
            target.read_to_end(&mut bytes).unwrap();
            assert!(child.wait().unwrap().success());
            assert!(bytes.len() < 4 * 1024 * 1024);
            let marker = bytes
                .windows(10)
                .position(|bytes| bytes == b"recovered\n")
                .unwrap();
            assert!(
                !bytes[marker..].contains(&0xa5),
                "canceled output continued after return"
            );
        }
    }

    #[test]
    fn blocked_native_input_retains_partial_bytes_for_the_next_read() {
        let mut child = child("input");
        let acknowledgement = acknowledgement(child.stderr.take().unwrap());
        child.stdin.as_mut().unwrap().write_all(b"part").unwrap();
        if acknowledgement
            .recv_timeout(Duration::from_secs(5))
            .is_err()
        {
            let _ = child.kill();
            let _ = child.wait();
            panic!("native input did not acknowledge cancellation");
        }
        child.stdin.take().unwrap().write_all(b"ial\n").unwrap();
        assert!(child.wait().unwrap().success());
    }
}
