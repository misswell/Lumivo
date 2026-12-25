# 第三方资料

原实现参考以下版本的协议说明与行为。未打包参考仓库或 Python 运行时。

- [lumix-remote](https://github.com/sapoepsilon/lumix-remote/tree/985977636202bdeff5acaea82444c914834b1e1f)，MIT，Copyright (c) 2026 Lumix Remote contributors。参考 docs/protocol-research.md、docs/lumix-sync-wifi-flow.md、docs/bluetooth-research.md、docs/ble-prior-art.md、docs/camera-models.md、lumix/camera.py、lumix/didl.py、lumix/files.py、emulator/camera.py、emulator/card.py、emulator/servers.py。主要依据来自其他机型。
- [pylumix](https://github.com/abichinger/pylumix/tree/89a0da2e5f04c157f0ce9ffb77c63ad79bdb3356)，MIT，Copyright (c) 2026 Andreas Bichinger。参考 README.md、src/pylumix/core.py 中的 CLI、设备授权及浏览入口。

Apple 平台使用公开系统框架、CryptoKit 与 SQLite。Linux 使用本机 SQLite、OpenSSL EVP 接口。样本由 FFmpeg 的 testsrc2 生成，不含真实照片、录音、GPS 或人物信息。FFmpeg 本身不随 App 分发。

## MIT License

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
