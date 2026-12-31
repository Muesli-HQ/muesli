# TinyASR

Swift wrapper and prebuilt symbol-isolated static XCFramework for [dkaraush/tinyasr](https://github.com/dkaraush/tinyasr)
(Apache License 2.0; Silero VAD is MIT).

- **Source commit:** `ded454fb883c967cbb970a866170ada4b7f85fc9` (library API v10)
- **Slices:** `macos-arm64` (Apple Silicon, macOS 14.2+)
- **Symbol isolation:** Internal Rust stdlib symbols (including `_rust_eh_personality`) are localized during the build so `libtinyasr.a` never collides with FluidAudio's `libtext_processing_rs.a` under `--build-system native`.
- **Runtime:** Pure CPU SIMD (`i8mm` / `dotprod` / NEON) with Apple GCD (`dispatch_apply_f`) threading.

## Rebuilding

```bash
rustup target add aarch64-apple-darwin
rustup component add rust-src
./scripts/build_tinyasr_xcframework.sh
```
