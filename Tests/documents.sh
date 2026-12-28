#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/Library/Application Support" "$work/Library/Caches"
python3 - "$work" <<'PY'
from zipfile import ZipFile, ZIP_DEFLATED
from pathlib import Path
import sys
base=Path(sys.argv[1])
with ZipFile(base/'book.cbz','w') as z:
    z.write('manga-logo-red.png','10.png')
    z.write('Reader/Icons.xcassets/iOSIcon.appiconset/icon.png','2.png',ZIP_DEFLATED)
with ZipFile(base/'book.epub','w',compression=ZIP_DEFLATED) as z:
    z.writestr('META-INF/container.xml','<container><rootfile full-path="OEBPS/book.opf"/></container>')
    z.writestr('OEBPS/book.opf','<package><manifest><item id="a" href="ch.xhtml"/><item id="b" href="b.png"/></manifest><spine><itemref idref="b"/><itemref idref="a"/></spine></package>')
    z.writestr('OEBPS/ch.xhtml','<html><img src="../a.png"/></html>')
    z.write('manga-logo-red.png','OEBPS/b.png')
    z.write('Reader/Icons.xcassets/iOSIcon.appiconset/icon.png','a.png')
with ZipFile(base/'large-chapters.epub','w',compression=ZIP_DEFLATED) as z:
    z.writestr('META-INF/container.xml','<container><rootfile full-path="book.opf"/></container>')
    item = '<item id="a" href="ch.xhtml" media-type="application/xhtml+xml"/>'
    spine = '<itemref idref="a"/>' * 9
    z.writestr('book.opf',f'<package><manifest>{item}</manifest><spine>{spine}</spine></package>')
    z.writestr('ch.xhtml','<html>' + ' ' * 4_000_000 + '</html>')
    z.writestr('invalid.xml',b'<html>\x00</html>')
(base/'broken.zip').write_bytes(b'bad'*100)
PY
cat > "$work/main.swift" <<'SWIFT'
import Foundation
import PDFKit
let base = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
precondition(library.path.hasPrefix(base.path))
let oversized = ComicEPUB(url: base.appendingPathComponent("large-chapters.epub"))
precondition((try? oversized.document("invalid.xml")) == nil)
do {
    try oversized.unpack(to: base)
    preconditionFailure("Cumulative chapter XML limit was ignored")
} catch CocoaError.fileReadTooLarge {}
print("EPUB XML encoding and cumulative size checks passed")
let source = base.appendingPathComponent("book.cbz")
let first = try DocumentImport.load(source)
let next = try DocumentImport.load(base.appendingPathComponent("book.epub"))
let cbz = try Page.chapter(first), epub = try Page.chapter(next)
precondition(cbz.count == 2 && epub.count == 2 && first != next)
let a = try Data(contentsOf:cbz[0].id), b = try Data(contentsOf:epub[1].id)
precondition(a == b && fm.fileExists(atPath:source.path))
precondition((try? DocumentImport.load(base.appendingPathComponent("broken.zip"))) == nil)
precondition(folders(library).count == 2)
let pdf = PDFDocument()
pdf.insert(PDFPage(image:NSImage(data:a)!)!,at:0)
let pdfURL = base.appendingPathComponent("single.pdf")
precondition(pdf.write(to:pdfURL))
let pdfBook = try DocumentImport.load(pdfURL)
let pdfPages = try Page.chapter(pdfBook)
precondition(pdfPages.count == 1)
let picture = base.appendingPathComponent("image.png")
try a.write(to:picture)
let imageBook = try DocumentImport.load(picture)
let imagePages = try Page.chapter(imageBook)
precondition(imagePages.count == 1)
print("PDF and image import passed")
print("CBZ, EPUB order, duplicate title, source preservation and corrupt archive checks passed")
SWIFT
xcrun swiftc -D CHECKS -D MOBILE_IMPORT_TEST Reader/{Library,ReaderExtras,Companion,Studio,NetworkLibrary,Gallery,Pages,ReadingLayout,ReadingProgress,SyncManifest,EPUBImport}.swift "$work/main.swift" -o "$work/checks"
CFFIXED_USER_HOME="$work" "$work/checks" "$work"
