//! The exec step of a `hush run` child, chosen per platform.
//!
//! On macOS the exec disclaims responsibility by default. macOS charges privacy checks,
//! such as Local Network, to a process's responsible process, and a plain
//! `execve` keeps the root daemon in that role. The daemon has no grants and
//! cannot prompt, so the child's LAN connections would fail with
//! `EHOSTUNREACH` (#136). As its own responsible process, the child uses the
//! grants its own program holds. A program with no Local Network entry still
//! fails, see `docs/install.md`.

#[cfg(target_os = "macos")]
use anyhow::Context;
use anyhow::Result;

/// Replaces the calling process with a program and returns the errno when
/// that fails. Built before `fork`, so the child only reads it.
#[cfg(not(target_os = "macos"))]
pub(super) struct Exec;

#[cfg(not(target_os = "macos"))]
impl Exec {
    pub(super) fn new(_share_permissions: bool) -> Result<Self> {
        Ok(Self)
    }

    pub(super) unsafe fn replace_with(
        &self,
        program: *const libc::c_char,
        argv: *const *const libc::c_char,
        envp: *const *const libc::c_char,
    ) -> i32 {
        libc::execve(program, argv, envp);
        std::io::Error::last_os_error().raw_os_error().unwrap_or(0)
    }
}

/// `posix_spawn` with `POSIX_SPAWN_SETEXEC` is an exec of the calling process.
/// Libsyscall's wrapper builds its argument block on the stack and makes one
/// syscall, so it does not allocate in the forked child.
#[cfg(target_os = "macos")]
pub(super) struct Exec(libc::posix_spawnattr_t);

#[cfg(target_os = "macos")]
extern "C" {
    /// libSystem's spawn attribute that makes the new image its own
    /// responsible process. Exported since macOS 10.14, not in the SDK headers.
    fn responsibility_spawnattrs_setdisclaim(
        attrs: *mut libc::posix_spawnattr_t,
        disclaim: libc::c_int,
    ) -> libc::c_int;
}

#[cfg(target_os = "macos")]
impl Exec {
    pub(super) fn new(share_permissions: bool) -> Result<Self> {
        let mut attributes = std::mem::MaybeUninit::uninit();
        // SAFETY: init writes the attributes object, destroyed by Drop.
        spawn_check(unsafe { libc::posix_spawnattr_init(attributes.as_mut_ptr()) })?;
        // SAFETY: initialised by the call above.
        let mut this = Self(unsafe { attributes.assume_init() });
        // SAFETY: both calls set fields of the live attributes object.
        unsafe {
            spawn_check(libc::posix_spawnattr_setflags(
                &mut this.0,
                libc::POSIX_SPAWN_SETEXEC as libc::c_short,
            ))?;
            if !share_permissions {
                spawn_check(responsibility_spawnattrs_setdisclaim(&mut this.0, 1))?;
            }
        }
        Ok(this)
    }

    pub(super) unsafe fn replace_with(
        &self,
        program: *const libc::c_char,
        argv: *const *const libc::c_char,
        envp: *const *const libc::c_char,
    ) -> i32 {
        // Returns the errno itself, and only on failure.
        libc::posix_spawn(
            std::ptr::null_mut(),
            program,
            std::ptr::null(),
            &self.0,
            argv.cast(),
            envp.cast(),
        )
    }
}

#[cfg(target_os = "macos")]
impl Drop for Exec {
    fn drop(&mut self) {
        // SAFETY: destroys the object initialised in `new`.
        unsafe { libc::posix_spawnattr_destroy(&mut self.0) };
    }
}

#[cfg(target_os = "macos")]
fn spawn_check(code: libc::c_int) -> Result<()> {
    match code {
        0 => Ok(()),
        code => Err(std::io::Error::from_raw_os_error(code)).context("spawn attributes"),
    }
}
