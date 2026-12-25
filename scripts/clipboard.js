// Read the macOS pasteboard without changing it.
ObjC.import("AppKit");

function run(argv) {
  const pasteboard = $.NSPasteboard.generalPasteboard;
  const items = pasteboard.pasteboardItems;
  const paths = [];
  for (let i = 0; i < items.count; i++) {
    const item = items.objectAtIndex(i);
    const value = item.stringForType($.NSPasteboardTypeFileURL);
    if (!value.isNil()) {
      const url = $.NSURL.URLWithString(value);
      if (!url.isNil() && url.isFileURL) paths.push(ObjC.unwrap(url.path));
    }
  }
  if (paths.length) return JSON.stringify({ paths });

  const png = pasteboard.dataForType($.NSPasteboardTypePNG);
  let image = png;
  if (png.isNil()) {
    const tiff = pasteboard.dataForType($.NSPasteboardTypeTIFF);
    if (!tiff.isNil()) {
      const bitmap = $.NSBitmapImageRep.imageRepWithData(tiff);
      if (bitmap.isNil()) throw Error("Could not decode the clipboard image.");
      image = bitmap.representationUsingTypeProperties(4, $.NSDictionary.dictionary);
      if (image.isNil()) throw Error("Could not convert the clipboard image to PNG.");
    }
  }
  if (!image.isNil()) {
    if (!image.writeToFileAtomically(argv[0], true)) throw Error("Could not save the clipboard image.");
    return JSON.stringify({ paths: [argv[0]], screenshot: true });
  }

  const text = pasteboard.stringForType($.NSPasteboardTypeString);
  return JSON.stringify(text.isNil() ? {} : { text: ObjC.unwrap(text) });
}
