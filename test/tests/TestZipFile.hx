package tests;

import haxe.crypto.Crc32;
import haxe.io.Bytes;
import haxe.io.BytesInput;
import haxe.io.BytesOutput;
import haxe.zip.Entry;
import haxe.zip.Reader;
import sys.FileSystem;
import sys.io.File;
import haxelib.Data;
import haxelib.server.ZipFile;

using StringTools;

private typedef TestFile = {
	name:String,
	content:String,
	/** 0 (stored, the default) or 8 (deflated), or anything else to test unsupported methods. **/
	?method:Int,
	/** The name in the local file header, if it should differ from `name`. **/
	?localName:String,
	/** Leave this file out of the central directory. **/
	?hidden:Bool,
	/** The uncompressed size to put in the headers, if it should differ from the length of `content`. **/
	?fileSize:Int,
}

private typedef ZipOptions = {
	/** The size of the data descriptors to write: 0 (none, the default), 12 (without signature), or 16 (with signature). **/
	?descriptor:Int,
	?comment:String,
	/** Data to put before the first entry, like a self-extracting archive. **/
	?prefix:String,
}

class TestZipFile extends TestBase {
	static final dir = "tmp/zipfile";

	override function setup() {
		FileSystem.createDirectory(dir);
	}

	override function tearDown() {
		deleteDirectory(dir);
	}

	public function testMatchesReader() {
		var count = 0;
		for (item in FileSystem.readDirectory("test/libraries")) {
			if (!item.endsWith(".zip"))
				continue;
			var path = 'test/libraries/$item';
			assertSameAsReader(path);
			ZipFile.open(path).verifyLocalHeaders();
			count++;
		}
		assertTrue(count > 0);
	}

	public function testStoredDeflatedEmptyAndDirectory() {
		var path = writeZip("files.zip", [
			{name: "stored.txt", content: "stored content", method: 0},
			{name: "deflated.txt", content: [for (_ in 0...1000) "deflated content"].join("\n"), method: 8},
			{name: "empty-stored.txt", content: "", method: 0},
			{name: "empty-deflated.txt", content: "", method: 8},
			{name: "dir/", content: ""},
			{name: "dir/nested.txt", content: "nested", method: 8},
		]);
		var zip = ZipFile.open(path);
		zip.verifyLocalHeaders();
		assertEquals("stored.txt,deflated.txt,empty-stored.txt,empty-deflated.txt,dir/,dir/nested.txt", [for (e in zip.entries) e.fileName].join(","));
		for (e in zip.entries)
			assertEquals(null, e.data);
		assertEquals("stored content", read(zip, "stored.txt"));
		assertEquals([for (_ in 0...1000) "deflated content"].join("\n"), read(zip, "deflated.txt"));
		assertEquals("", read(zip, "empty-stored.txt"));
		assertEquals("", read(zip, "empty-deflated.txt"));
		assertEquals("nested", read(zip, "dir/nested.txt"));
		// reading does not change the entries
		for (e in zip.entries)
			assertEquals(null, e.data);
		assertSameAsReader(path);
	}

	public function testDataDescriptor() {
		for (descriptor in [12, 16]) {
			var path = writeZip('descriptor$descriptor.zip', [
				{name: "a.txt", content: [for (_ in 0...1000) "aaa"].join(""), method: 8},
				{name: "b.txt", content: "bbb", method: 8},
			], {descriptor: descriptor});
			var zip = ZipFile.open(path);
			zip.verifyLocalHeaders();
			assertEquals([for (_ in 0...1000) "aaa"].join(""), read(zip, "a.txt"));
			assertEquals("bbb", read(zip, "b.txt"));
			assertSameAsReader(path);
		}
	}

	public function testStoredEntryWithDataDescriptor() {
		// haxe.zip.Reader cannot read this, so it should not pass verifyLocalHeaders
		var path = writeZip("stored-descriptor.zip", [{name: "a.txt", content: "aaa", method: 0}], {descriptor: 16});
		var zip = ZipFile.open(path);
		assertEquals("aaa", read(zip, "a.txt"));
		assertThrows(zip.verifyLocalHeaders, "has no size in its local file header");
	}

	public function testComment() {
		// a comment that looks like an end of central directory record should not confuse the reader
		var fakeRecord = Bytes.alloc(22);
		fakeRecord.setInt32(0, 0x06054B50);
		var path = writeZip("comment.zip", [{name: "a.txt", content: "aaa", method: 8}], {comment: "comment " + fakeRecord.toString()});
		var zip = ZipFile.open(path);
		zip.verifyLocalHeaders();
		assertEquals("aaa", read(zip, "a.txt"));
	}

	public function testEmptyZip() {
		var zip = ZipFile.open(writeZip("empty.zip", []));
		zip.verifyLocalHeaders();
		assertEquals(0, zip.entries.length);
	}

	public function testInvalidZip() {
		File.saveContent('$dir/text.zip', "this is not a zip file");
		assertThrows(() -> ZipFile.open('$dir/text.zip'), "end of central directory not found");

		File.saveContent('$dir/empty-file.zip', "");
		assertThrows(() -> ZipFile.open('$dir/empty-file.zip'), "end of central directory not found");

		var bytes = File.getBytes(writeZip("truncated.zip", [{name: "a.txt", content: "aaa"}]));
		File.saveBytes('$dir/truncated.zip', bytes.sub(0, bytes.length - 5));
		assertThrows(() -> ZipFile.open('$dir/truncated.zip'), "end of central directory not found");

		assertThrows(() -> ZipFile.open('$dir/does-not-exist.zip'));
	}

	public function testUnsupportedCompression() {
		var path = writeZip("lzma.zip", [{name: "a.txt", content: "aaa", method: 14}]);
		assertThrows(() -> ZipFile.open(path), "Unsupported compression 14");
	}

	public function testLocalHeaderMismatch() {
		var path = writeZip("renamed.zip", [
			{name: "a.txt", content: "aaa"},
			{name: "b.txt", content: "bbb", localName: "c.txt"},
		]);
		var zip = ZipFile.open(path);
		assertEquals("aaa", read(zip, "a.txt"));
		assertThrows(() -> read(zip, "b.txt"), "does not match the central directory");
		assertThrows(zip.verifyLocalHeaders, "does not match the central directory");
	}

	public function testEntryMissingFromCentralDirectory() {
		// haxe.zip.Reader, used by clients, would see the hidden entries
		for (hiddenIndex in 0...3) {
			var files:Array<TestFile> = [
				{name: "a.txt", content: "aaa"},
				{name: "b.txt", content: "bbb"},
				{name: "c.txt", content: "ccc"},
			];
			files[hiddenIndex].hidden = true;
			var zip = ZipFile.open(writeZip('hidden$hiddenIndex.zip', files));
			assertEquals(2, zip.entries.length);
			assertThrows(zip.verifyLocalHeaders, "unexpected data before");
		}
	}

	public function testPrefixedZip() {
		var zip = ZipFile.open(writeZip("prefixed.zip", [{name: "a.txt", content: "aaa", method: 8}], {prefix: "#!/bin/sh\n"}));
		assertEquals("aaa", read(zip, "a.txt"));
		assertThrows(zip.verifyLocalHeaders, "unexpected data before a.txt");
	}

	public function testReadTo() {
		// letters from a fixed pseudo-random sequence, which do not compress well, so that the compressed data spans several chunks too
		var seed = 1;
		var random = new StringBuf();
		for (_ in 0...200000) {
			seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF;
			random.addChar("a".code + (seed >> 16) % 26);
		}
		var path = writeZip("readto.zip", [
			{name: "stored.txt", content: "stored content", method: 0},
			{name: "deflated.txt", content: [for (_ in 0...1000) "deflated content"].join("\n"), method: 8},
			{name: "random-stored.txt", content: random.toString(), method: 0},
			{name: "random-deflated.txt", content: random.toString(), method: 8},
			{name: "empty-stored.txt", content: "", method: 0},
			{name: "empty-deflated.txt", content: "", method: 8},
			{name: "dir/", content: ""},
		]);
		var zip = ZipFile.open(path);
		for (chunkSize in [1, 7, 1000, 1 << 16, 1 << 20])
			for (e in zip.entries)
				assertEquals(zip.read(e).toHex(), readTo(zip, e, chunkSize).toHex());
		assertEquals(random.toString(), readTo(zip, zip.entries.filter(e -> e.fileName == "random-deflated.txt").first()).toString());
		// readTo does not change the entries
		for (e in zip.entries)
			assertEquals(null, e.data);
	}

	public function testReadToInvalidData() {
		var content = [for (_ in 0...1000) "deflated content"].join("\n");
		for (fileSize in [content.length - 1, content.length + 1, 0x7FFFFFFF]) {
			var zip = ZipFile.open(writeZip('size$fileSize.zip', [{name: "a.txt", content: content, method: 8, fileSize: fileSize}]));
			var entry = zip.entries.first();
			// read allocates `fileSize` bytes up front, which it cannot do for the largest size
			if (fileSize != 0x7FFFFFFF)
				assertThrows(() -> zip.read(entry), "Invalid compressed data");
			for (chunkSize in [7, 1 << 16])
				assertThrows(() -> readTo(zip, entry, chunkSize), "Invalid compressed data");
		}

		// a deflate block of the reserved type 3
		var path = writeZip("corrupt.zip", [{name: "a.txt", content: content, method: 8}]);
		var bytes = File.getBytes(path);
		bytes.set(30 + "a.txt".length, 0xFF);
		File.saveBytes(path, bytes);
		var zip = ZipFile.open(path);
		assertThrows(() -> zip.read(zip.entries.first()));
		assertThrows(() -> readTo(zip, zip.entries.first()));
	}

	public function testReadToEntryOfAnotherZip() {
		var a = ZipFile.open(writeZip("a.zip", [{name: "a.txt", content: "aaa"}]));
		var b = ZipFile.open(writeZip("b.zip", [{name: "a.txt", content: "bbb"}]));
		assertEquals("bbb", readTo(b, b.entries.first()).toString());
		assertThrows(() -> readTo(b, a.entries.first()), "is not in");
	}

	public function testReadEntryOfAnotherZip() {
		var a = ZipFile.open(writeZip("a.zip", [{name: "a.txt", content: "aaa"}]));
		var b = ZipFile.open(writeZip("b.zip", [{name: "a.txt", content: "bbb"}]));
		assertEquals("bbb", b.read(b.entries.first()).toString());
		assertThrows(() -> b.read(a.entries.first()), "is not in");
	}

	public function testData() {
		var zip = ZipFile.open("test/libraries/libDeep.zip");
		assertEquals("libDeep/", Data.locateBasePath(zip.entries));
		assertEquals(null, Data.readDoc(zip.entries, zip.read));
		var info = Data.readDataFromZip(zip.entries, CheckData, zip.read);
		assertEquals("Deep", info.name);
		Data.checkClassPath(zip.entries, info);

		var results = [
			"DocumentationFiles" => true,
			"BadMetaJson" => false,
			"BadMetaJson2" => false,
			"BadDefineJson" => false
		];
		for (r => valid in results) {
			var zip = ZipFile.open('test/libraries/lib$r.zip');
			var info = Data.readDataFromZip(zip.entries, CheckData, zip.read);
			var passed = try {
				Data.checkDocumentation(zip.entries, info, zip.read);
				true;
			} catch (e:Dynamic) false;
			assertEquals(valid, passed);
		}

		var zip = ZipFile.open("test/libraries/libWithGitFolder.zip");
		assertThrows(() -> Data.checkDisallowedFiles(zip.entries), ".git");
	}

	static function readTo(zip:ZipFile, entry:Entry, ?chunkSize:Int):Bytes {
		var output = new BytesOutput();
		if (chunkSize == null)
			zip.readTo(entry, output);
		else
			zip.readTo(entry, output, chunkSize);
		return output.getBytes();
	}

	function read(zip:ZipFile, name:String):String {
		for (e in zip.entries)
			if (e.fileName == name)
				return zip.read(e).toString();
		throw 'No entry named $name';
	}

	/** Checks that `ZipFile` reads the same entries and contents as `haxe.zip.Reader`. **/
	function assertSameAsReader(path:String) {
		var input = File.read(path, true);
		var expected = Lambda.array(Reader.readZip(input));
		input.close();
		var zip = ZipFile.open(path);
		var actual = Lambda.array(zip.entries);
		assertEquals(expected.length, actual.length);
		for (i in 0...expected.length) {
			var e = expected[i], a = actual[i];
			assertEquals(e.fileName, a.fileName);
			assertEquals(e.fileSize, a.fileSize);
			assertEquals(e.fileTime.getTime(), a.fileTime.getTime());
			assertEquals(Reader.unzip(e).toHex(), zip.read(a).toHex());
			assertEquals(Reader.unzip(e).toHex(), readTo(zip, a).toHex());
		}
	}

	function assertThrows(f:() -> Void, ?messageContains:String, ?pos:haxe.PosInfos) {
		var message = try {
			f();
			null;
		} catch (e:Dynamic) Std.string(e);
		if (message == null) {
			assertTrue(false, pos);
		} else if (messageContains != null && message.indexOf(messageContains) < 0) {
			trace('"$message" does not contain "$messageContains"');
			assertTrue(false, pos);
		} else {
			assertTrue(true, pos);
		}
	}

	/** Writes a zip file byte by byte, so that tests can produce unusual or broken zip files. **/
	static function writeZip(name:String, files:Array<TestFile>, ?options:ZipOptions):String {
		var descriptor = options != null && options.descriptor != null ? options.descriptor : 0;
		var out = new BytesOutput();
		out.bigEndian = false;
		if (options != null && options.prefix != null)
			out.writeString(options.prefix);

		var dosTime = (12 << 11) | (34 << 5) | (56 >> 1); // 12:34:56
		var dosDate = ((2024 - 1980) << 9) | (5 << 5) | 6; // 2024-05-06
		var flags = descriptor > 0 ? 8 : 0;
		var central = new BytesOutput();
		central.bigEndian = false;
		var centralCount = 0;

		for (file in files) {
			var method = file.method != null ? file.method : 0;
			var content = Bytes.ofString(file.content);
			var crc = Crc32.make(content);
			var data = if (method == 8) {
				var entry:Entry = {
					fileName: file.name,
					fileSize: content.length,
					fileTime: Date.now(),
					compressed: false,
					dataSize: content.length,
					data: content,
					crc32: crc,
				};
				haxe.zip.Tools.compress(entry, 9);
				entry.data;
			} else content;
			var fileSize = file.fileSize != null ? file.fileSize : content.length;
			var offset = out.length;
			var localName = file.localName != null ? file.localName : file.name;

			out.writeInt32(0x04034B50);
			out.writeUInt16(20); // version needed
			out.writeUInt16(flags);
			out.writeUInt16(method);
			out.writeUInt16(dosTime);
			out.writeUInt16(dosDate);
			out.writeInt32(descriptor > 0 ? 0 : crc);
			out.writeInt32(descriptor > 0 ? 0 : data.length);
			out.writeInt32(descriptor > 0 ? 0 : fileSize);
			out.writeUInt16(localName.length);
			out.writeUInt16(0); // extra field length
			out.writeString(localName);
			out.write(data);
			if (descriptor == 16)
				out.writeInt32(0x08074B50);
			if (descriptor > 0) {
				out.writeInt32(crc);
				out.writeInt32(data.length);
				out.writeInt32(fileSize);
			}

			if (file.hidden == true)
				continue;
			centralCount++;
			central.writeInt32(0x02014B50);
			central.writeUInt16(20); // version made by
			central.writeUInt16(20); // version needed
			central.writeUInt16(flags);
			central.writeUInt16(method);
			central.writeUInt16(dosTime);
			central.writeUInt16(dosDate);
			central.writeInt32(crc);
			central.writeInt32(data.length);
			central.writeInt32(fileSize);
			central.writeUInt16(file.name.length);
			central.writeUInt16(0); // extra field length
			central.writeUInt16(0); // comment length
			central.writeUInt16(0); // disk number
			central.writeUInt16(0); // internal attributes
			central.writeInt32(0); // external attributes
			central.writeInt32(offset);
			central.writeString(file.name);
		}

		var centralBytes = central.getBytes();
		var centralOffset = out.length;
		out.write(centralBytes);
		var comment = options != null && options.comment != null ? options.comment : "";
		out.writeInt32(0x06054B50);
		out.writeUInt16(0); // disk number
		out.writeUInt16(0); // disk with central directory
		out.writeUInt16(centralCount);
		out.writeUInt16(centralCount);
		out.writeInt32(centralBytes.length);
		out.writeInt32(centralOffset);
		out.writeUInt16(comment.length);
		out.writeString(comment);

		var path = '$dir/$name';
		File.saveBytes(path, out.getBytes());
		return path;
	}
}
