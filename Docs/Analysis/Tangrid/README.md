# Tangrid 分析证据索引

结论在 `../Tangrid.md`。这里是原始产出，未提交前请勿当作文档引用。

| 文件 | 大小 | 内容 | 生成方式 |
| --- | --- | --- | --- |
| `tangrid-macho.json` | 932KB | 段、加载命令、符号表、架构 | `rea inspect-macho` |
| `tangrid-signature.json` | 6KB | CDHash、权限位、签名链 | `rea inspect-signature` |
| `tangrid-info-plist.json` | 0.9KB | bundle 元数据 | `rea inspect-plist --relative-path Contents/Info.plist` |
| `tangrid-dispatch-metadata.json` | 4.3MB | 479 ObjC 类 / 1104 ivar / 704 dispatch 实现 | `rea inspect-native-dispatch-metadata` |
| `tangrid-ghidra-arm64-v2.json` | 11KB | Ghidra 12.1.4 导入完成后的 program 概览 | `rea analyze <arm64 slice> --provider ghidra --snapshot` |
| `tangrid-strings-arm64.txt` | 750KB / 50,857 行 | 全量字符串（源文件名、日志点、私有 API 名） | `strings -a -arch arm64` |
| `tangrid-swift-types.txt` | 21KB | 480 个 mangled Swift 类型 | 由 strings 提取 |
| `tangrid-undefined-symbols.txt` | 180KB | 4253 个外部符号 | `nm -arch arm64 -u` |
| `search-readiness.json` | 12KB | 就绪相关字符串命中 | `rea search … Readiness` |
| `search-settled.json` | 3KB | `settledDisplayPublisher` 命中 | `rea search … settledDisplayPublisher` |
| `xrefs-settle.json` | 3KB | 空数组（relative-pointer 字符串无 CodeRef） | `rea xrefs … 0x100a7bba0` |

复现命令见 `../Tangrid.md` §1。arm64 切片在 `/tmp/tangrid-re/Tangrid-arm64`（13,842,480 B，`sha256 aa0298ec…`），`/tmp` 会清理，需要重跑先 `lipo -thin`。
