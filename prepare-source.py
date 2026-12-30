"""Build from the checked-out KeyCat archive implementation and display tables."""
import json
from pathlib import Path
import re
import sys

repo, output = (Path(value) for value in sys.argv[1:])
archive = (repo / "mac/ArchiveController.swift").read_text()
archive = archive.split("\n@MainActor\nfinal class DeskCatArchiveController", 1)[0]
archive = archive.replace("private enum CatLibraryError", "enum CatLibraryError")
archive = archive.replace("private struct CatClip", "struct CatClip")
archive = archive.replace("private final class CatClipboardLibrary", "final class CatClipboardLibrary")
archive = archive.replace("    init(url: URL) { self.url = url }", """    private let originalsRoot: URL
    init(url: URL, originalsRoot: URL) {
        self.url = url
        self.originalsRoot = originalsRoot
    }""")
archive = archive.replace("""    private var originalsRoot: URL {
        DeskCatLegacy.originalsRoot
    }

""", "")
start = archive.index("        // Only remove byte-identical generated copies.")
end = archive.index("\n    }", start)
archive = archive[:start] + archive[end:]
archive = archive.replace('        let oldNamed = oldFolder.appendingPathComponent(oldName)\n', '')
archive = archive.replace('        let oldFolder = namedOriginalFolder(legacy)\n', '')
start = archive.index('                        let length = Int(sqlite3_column_bytes', archive.index("func backfillOriginals"))
end = archive.index('                        _ = try materializeFileArchives', start)
archive = archive[:start] + archive[end:]
archive = archive.replace('            if existingFolder != folder { try fm.moveItem(at: existingFolder, to: folder) }\n            return roots(folder)', '            return roots(existingFolder)')
archive = archive.replace(
    "                if DeskCatFeatures.enabled(.clipboardMirror) {\n", ""
).replace(
    "                    }\n                }\n            } catch {\n                throw CatLibraryError.message(",
    "                    }\n            } catch {\n                throw CatLibraryError.message(", 1
)
archive = archive[:archive.index('    func list(completion:')] + "}\n"
# Keep the original source's chunking and verification while limiting this helper to
# additive exports. Check that destructive legacy paths and app policy are absent.
assert 'DeskCatLegacy.' not in archive and 'DeskCatFeatures.' not in archive
assert 'try removeIdentical' not in archive and 'moveItem(at: existingFolder' not in archive
# Do not inspect cloud-only files during capture.
archive = archive.replace('            let attrs = try FileManager.default.attributesOfItem(atPath: source.path)\n', '''            guard locallyAvailable(source) else {
                throw fileArchiveError("文件未在本机下载或无法读取")
            }
            let attrs = try FileManager.default.attributesOfItem(atPath: source.path)
''')
(output / "ClipboardArchive.swift").write_text(archive)

page = (repo / "web/stats-extra.js").read_text()
mappings = {}
for name in ("categoryLabels", "nameLabels", "symbols", "specialKeys"):
    block = re.search(r"const " + name + r" = \{(.*?)\n\s*\};", page, re.S).group(1)
    rows = re.findall(r"^\s*(?:'([^']+)'|(\w+)):\s*'([^']*)'", block, re.M)
    assert rows, name
    mappings[name] = {quoted or plain: value for quoted, plain, value in rows}
(output / "InputNames.json").write_text(json.dumps(mappings, ensure_ascii=False))
