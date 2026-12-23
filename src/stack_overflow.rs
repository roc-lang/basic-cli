//! Reports a stack overflow as a Roc crash instead of letting the process die
//! silently from the resulting memory fault.
//!
//! Roc leaves this to the host. Rust's own handler is installed by the startup
//! code of a Rust executable, which this C-ABI host does not have.

const MESSAGE: &str = "[ROC CRASHED] This Roc program overflowed its stack memory. This usually \
                       means there is very deep or infinite recursion somewhere in the code.\n";

/// The exit code of any other Roc crash.
const EXIT_CODE: u8 = 1;

/// Call this on every thread that runs Roc code, before it does.
pub(crate) fn install_for_current_thread() {
    sys::install_for_current_thread();
}

#[cfg(unix)]
mod sys {
    use super::{EXIT_CODE, MESSAGE};
    use std::cell::Cell;
    use std::mem::MaybeUninit;
    use std::sync::Once;

    /// Room for the handler plus the CPU state the kernel saves for it.
    const ALT_STACK_SIZE: usize = 64 * 1024;

    /// How far from the stack pointer an overflowing access may land. A large
    /// frame can be touched well above the stack pointer, or probed below it.
    const MAX_FRAME_SIZE: usize = 1024 * 1024;

    thread_local! {
        static ALT_STACK: AltStack = AltStack::install();
        /// An address close to where the thread's stack begins.
        static STACK_START: Cell<usize> = const { Cell::new(0) };
    }

    /// The overflowed stack has no room left to run the handler on.
    struct AltStack {
        _memory: Box<[MaybeUninit<u8>]>,
    }

    impl AltStack {
        fn install() -> Self {
            let mut memory = Box::new_uninit_slice(ALT_STACK_SIZE);
            let stack = libc::stack_t {
                ss_sp: memory.as_mut_ptr().cast(),
                ss_flags: 0,
                ss_size: ALT_STACK_SIZE,
            };
            unsafe { libc::sigaltstack(&stack, std::ptr::null_mut()) };
            Self { _memory: memory }
        }
    }

    impl Drop for AltStack {
        fn drop(&mut self) {
            let disabled = libc::stack_t {
                ss_sp: std::ptr::null_mut(),
                ss_flags: libc::SS_DISABLE,
                // macOS rejects a size below its minimum even when disabling.
                ss_size: ALT_STACK_SIZE,
            };
            unsafe { libc::sigaltstack(&disabled, std::ptr::null_mut()) };
        }
    }

    pub(super) fn install_for_current_thread() {
        static INSTALL_HANDLER: Once = Once::new();

        let stack_start = 0u8;
        STACK_START.set(&raw const stack_start as usize);
        ALT_STACK.with(|_| {});
        INSTALL_HANDLER.call_once(|| unsafe {
            let mut action: libc::sigaction = std::mem::zeroed();
            action.sa_sigaction = handle_fault
                as extern "C" fn(libc::c_int, *mut libc::siginfo_t, *mut libc::c_void)
                as libc::sighandler_t;
            action.sa_flags = libc::SA_SIGINFO | libc::SA_ONSTACK;
            libc::sigemptyset(&mut action.sa_mask);
            // macOS reports a hit on the guard page as SIGBUS.
            libc::sigaction(libc::SIGSEGV, &action, std::ptr::null_mut());
            libc::sigaction(libc::SIGBUS, &action, std::ptr::null_mut());
        });
    }

    /// Only async-signal-safe calls are allowed here.
    extern "C" fn handle_fault(
        signal: libc::c_int,
        info: *mut libc::siginfo_t,
        context: *mut libc::c_void,
    ) {
        unsafe {
            let address = (*info).si_addr() as usize;
            if is_stack_overflow(address, stack_pointer(context.cast()), STACK_START.get()) {
                crate::tty::restore_from_fault_handler();
                libc::write(libc::STDERR_FILENO, MESSAGE.as_ptr().cast(), MESSAGE.len());
                libc::_exit(EXIT_CODE.into());
            }
            // Returning repeats any other fault, which now ends the process.
            libc::signal(signal, libc::SIG_DFL);
        }
    }

    /// Memory near the stack pointer is only inaccessible past the end of the
    /// stack. This does not compare against the stack's bounds because musl
    /// cannot report them for the main thread, whose stack grows on demand.
    fn is_stack_overflow(address: usize, stack_pointer: usize, stack_start: usize) -> bool {
        address < stack_start && address.abs_diff(stack_pointer) <= MAX_FRAME_SIZE
    }

    unsafe fn stack_pointer(context: *const libc::ucontext_t) -> usize {
        #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
        let stack_pointer = (*context).uc_mcontext.gregs[libc::REG_RSP as usize];
        #[cfg(all(target_os = "linux", target_arch = "aarch64"))]
        let stack_pointer = (*context).uc_mcontext.sp;
        #[cfg(all(target_os = "macos", target_arch = "x86_64"))]
        let stack_pointer = (*(*context).uc_mcontext).__ss.__rsp;
        #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
        let stack_pointer = (*(*context).uc_mcontext).__ss.__sp;
        stack_pointer as usize
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        const STACK_START: usize = 0x7000_0000;
        const STACK_END: usize = STACK_START - 8 * 1024 * 1024;

        #[test]
        fn faults_around_an_exhausted_stack_pointer_are_overflows() {
            for (address, stack_pointer) in [
                (STACK_END - 8, STACK_END),
                (STACK_END - 8, STACK_END - 64 * 1024),
                (STACK_END - 64 * 1024, STACK_END + 16),
            ] {
                assert!(is_stack_overflow(address, stack_pointer, STACK_START));
            }
        }

        #[test]
        fn faults_elsewhere_are_not_overflows() {
            let stack_pointer = STACK_START - 4096;
            for address in [0, STACK_END - 8, STACK_START + 4096, usize::MAX] {
                assert!(!is_stack_overflow(address, stack_pointer, STACK_START));
            }
        }
    }
}

#[cfg(windows)]
mod sys {
    use super::{EXIT_CODE, MESSAGE};
    use std::sync::Once;
    use windows_sys::Win32::Foundation::EXCEPTION_STACK_OVERFLOW;
    use windows_sys::Win32::Storage::FileSystem::WriteFile;
    use windows_sys::Win32::System::Console::{GetStdHandle, STD_ERROR_HANDLE};
    use windows_sys::Win32::System::Diagnostics::Debug::{
        AddVectoredExceptionHandler, EXCEPTION_CONTINUE_SEARCH, EXCEPTION_POINTERS,
    };
    use windows_sys::Win32::System::Threading::{
        GetCurrentProcess, SetThreadStackGuarantee, TerminateProcess,
    };

    /// Stack that stays available to the handler after an overflow.
    const HANDLER_STACK_SIZE: u32 = 32 * 1024;

    pub(super) fn install_for_current_thread() {
        static INSTALL_HANDLER: Once = Once::new();

        let mut size = HANDLER_STACK_SIZE;
        unsafe { SetThreadStackGuarantee(&mut size) };
        INSTALL_HANDLER.call_once(|| unsafe {
            AddVectoredExceptionHandler(1, Some(handle_exception));
        });
    }

    unsafe extern "system" fn handle_exception(info: *mut EXCEPTION_POINTERS) -> i32 {
        unsafe {
            if (*(*info).ExceptionRecord).ExceptionCode == EXCEPTION_STACK_OVERFLOW {
                crate::tty::restore_from_fault_handler();
                let mut written = 0;
                WriteFile(
                    GetStdHandle(STD_ERROR_HANDLE),
                    MESSAGE.as_ptr(),
                    MESSAGE.len() as u32,
                    &mut written,
                    std::ptr::null_mut(),
                );
                // ExitProcess would run DLL cleanup on the exhausted stack.
                TerminateProcess(GetCurrentProcess(), EXIT_CODE.into());
            }
        }
        EXCEPTION_CONTINUE_SEARCH
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::{Command, Output};

    const CHILD: &str = "ROC_HOST_FAULT_TEST_CHILD";

    /// Run `fault` on a new thread of a child process, which it must end.
    fn output_of_child(test: &str, fault: fn()) -> Output {
        if std::env::var_os(CHILD).is_some() {
            let _ = std::thread::spawn(move || {
                install_for_current_thread();
                fault();
            })
            .join();
            unreachable!("the fault did not end the process");
        }
        let module = module_path!().split_once("::").unwrap().1;
        Command::new(std::env::current_exe().unwrap())
            .args(["--exact", &format!("{module}::{test}"), "--nocapture"])
            .env(CHILD, "1")
            .output()
            .unwrap()
    }

    #[allow(unconditional_recursion)]
    #[inline(never)]
    fn recurse(depth: u64) -> u64 {
        std::hint::black_box(recurse(std::hint::black_box(depth + 1))) + 1
    }

    #[test]
    fn an_overflow_is_reported_as_a_roc_crash() {
        let output = output_of_child("an_overflow_is_reported_as_a_roc_crash", || {
            recurse(0);
        });

        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(stderr.ends_with(MESSAGE), "{stderr}");
        assert_eq!(output.status.code(), Some(EXIT_CODE.into()));
    }

    #[cfg(unix)]
    #[test]
    fn any_other_fault_still_ends_the_process_with_its_signal() {
        use std::os::unix::process::ExitStatusExt;

        let output = output_of_child(
            "any_other_fault_still_ends_the_process_with_its_signal",
            || unsafe {
                let page = libc::mmap(
                    std::ptr::null_mut(),
                    1,
                    libc::PROT_NONE,
                    libc::MAP_PRIVATE | libc::MAP_ANON,
                    -1,
                    0,
                );
                page.cast::<u8>().read_volatile();
            },
        );

        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(!stderr.contains(MESSAGE), "{stderr}");
        let signal = output.status.signal();
        assert!(
            matches!(signal, Some(libc::SIGSEGV | libc::SIGBUS)),
            "{signal:?}"
        );
    }
}
