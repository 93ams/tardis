// node pack.js [file]: the extension as a .vsix, which VS Code installs. A
// .vsix is a zip of the extension and two lists of what is in it; nothing
// is compressed here.
'use strict';
const fs = require('node:fs');
const path = require('node:path');
const { crc32 } = require('node:zlib');

const own = JSON.parse(fs.readFileSync(path.join(__dirname, 'package.json'), 'utf8'));
const xml = (s) => s.replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c]);
const manifest = `<?xml version="1.0" encoding="utf-8"?>
<PackageManifest Version="2.0.0" xmlns="http://schemas.microsoft.com/developer/vsx-schema/2011">
  <Metadata>
    <Identity Language="en-US" Id="${xml(own.name)}" Version="${xml(own.version)}" Publisher="${xml(own.publisher)}"/>
    <DisplayName>${xml(own.displayName)}</DisplayName>
    <Description xml:space="preserve">${xml(own.description)}</Description>
    <Properties><Property Id="Microsoft.VisualStudio.Code.Engine" Value="${xml(own.engines.vscode)}"/></Properties>
  </Metadata>
  <Installation><InstallationTarget Id="Microsoft.VisualStudio.Code"/></Installation>
  <Dependencies/>
  <Assets><Asset Type="Microsoft.VisualStudio.Code.Manifest" Path="extension/package.json" Addressable="true"/></Assets>
</PackageManifest>
`;
const types = '<?xml version="1.0" encoding="utf-8"?>\n<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension=".json" ContentType="application/json"/><Default Extension=".js" ContentType="application/javascript"/><Default Extension=".vsixmanifest" ContentType="text/xml"/></Types>\n';
const files = [['extension.vsixmanifest', Buffer.from(manifest)], ['[Content_Types].xml', Buffer.from(types)]];
for (const name of ['package.json', 'core.js', 'extension.js']) files.push([`extension/${name}`, fs.readFileSync(path.join(__dirname, name))]);

const parts = [];
const index = [];
let at = 0;
for (const [name, data] of files) {
  // Version, flags, method, time, date (1 January 1980), then the sizes.
  const about = Buffer.alloc(26);
  about.writeUInt16LE(20, 0);
  about.writeUInt16LE(0x21, 8);
  about.writeUInt32LE(crc32(data), 10);
  about.writeUInt32LE(data.length, 14);
  about.writeUInt32LE(data.length, 18);
  about.writeUInt16LE(Buffer.byteLength(name), 22);
  const place = Buffer.alloc(14);
  place.writeUInt32LE(at, 10);
  index.push(Buffer.from([0x50, 0x4b, 1, 2, 20, 0]), about, place, Buffer.from(name));
  const local = [Buffer.from([0x50, 0x4b, 3, 4]), about, Buffer.from(name), data];
  parts.push(...local);
  at += Buffer.concat(local).length;
}
const list = Buffer.concat(index);
const end = Buffer.alloc(22);
end.writeUInt32LE(0x06054b50, 0);
end.writeUInt16LE(files.length, 8);
end.writeUInt16LE(files.length, 10);
end.writeUInt32LE(list.length, 12);
end.writeUInt32LE(at, 16);
const out = process.argv[2] ?? 'tardis.vsix';
fs.writeFileSync(out, Buffer.concat([...parts, list, end]));
console.log(out);
