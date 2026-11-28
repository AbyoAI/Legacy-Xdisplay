@echo off
REM Builds host\target\release\xdisplay-host.exe natively (needs Rust + Visual Studio Build Tools "Desktop development with C++").
where cargo >nul 2>nul || (echo Rust not found. Install it from https://rustup.rs and the "Build Tools for Visual Studio" ^(C++ workload^), then run this again. & exit /b 1)
cd /d "%~dp0host" || exit /b 1
cargo build --release || exit /b 1
echo.
echo Built: %cd%\target\release\xdisplay-host.exe
