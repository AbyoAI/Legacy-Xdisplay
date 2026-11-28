How prebuilt/xdisplay-host.exe was produced (Linux, no Windows SDK): Rust target x86_64-pc-windows-gnu,
linked with Zig's bundled mingw-w64 (pip install ziglang). zcc.template is the linker wrapper (replace
$WLIB with the folder holding libwindows.0.52.0.a from the windows_x86_64_gnu crate); stub.c supplies
exception-unwinding symbols that std references but that are never used with panic = "abort".
Build:  CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER=/path/to/zcc cargo build --release --target x86_64-pc-windows-gnu
You do NOT need any of this on Windows - use build-host.bat instead.
