package haxelib.server;

import haxe.io.Bytes;
import haxe.zip.Entry;
import haxe.io.Output;
import haxe.zip.Reader;
import haxe.zip.Uncompress;
import sys.io.File;
import sys.io.FileInput;
import sys.io.FileSeek;

/**
	Random access to the entries of a zip file on disk.

	`haxe.zip.Reader.readZip` reads the data of every entry into memory.
	`ZipFile` only reads the central directory, the index at the end of a zip file, when it is opened.
	The data of an entry is read from disk, and uncompressed, only when `read` or `readTo` is called for that entry.

	It accepts the same flags and compression methods as `haxe.zip.Reader`.
	Zip64 archives, multi-disk archives, and zip files of 2GB or larger are not supported.
**/
class ZipFile {
	static inline var LOCAL_FILE_HEADER = 0x04034B50;
	static inline var CENTRAL_DIRECTORY_HEADER = 0x02014B50;
	static inline var END_OF_CENTRAL_DIRECTORY = 0x06054B50;
	static inline var DATA_DESCRIPTOR = 0x08074B50;
	static inline var LOCAL_FILE_HEADER_SIZE = 30;
	static inline var CENTRAL_DIRECTORY_HEADER_SIZE = 46;
	static inline var END_OF_CENTRAL_DIRECTORY_SIZE = 22;
	static inline var MAX_COMMENT_SIZE = 0xFFFF;

	/** The path of the zip file. **/
	public var path(default, null):String;

	/**
		The entries listed in the central directory, in the order they are listed.

		The `data` field of these entries is always `null`.
		Use `read` to get the content of an entry.
	**/
	public var entries(default, null):List<Entry>;

	/** The offset of the central directory in the zip file. **/
	var centralDirectoryOffset:Int;

	/** The offset of the local file header of each entry in `entries`. **/
	var localHeaderOffsets:haxe.ds.ObjectMap<Entry, Int>;

	function new(path:String) {
		this.path = path;
		entries = new List();
		localHeaderOffsets = new haxe.ds.ObjectMap();
	}

	/**
		Opens the zip file at `path` and reads its central directory.

		Throws an exception if `path` is not a zip file, or if it uses a feature that is not supported.
	**/
	public static function open(path:String):ZipFile {
		var zip = new ZipFile(path);
		zip.withInput(zip.readCentralDirectory);
		return zip;
	}

	/**
		Reads and uncompresses the content of `entry`, which must be one of `entries`.
	**/
	public function read(entry:Entry):Bytes {
		if (!localHeaderOffsets.exists(entry))
			throw 'Entry ${entry.fileName} is not in $path';
		return withInput(function(input) {
			var dataOffset = readLocalHeader(input, entry, localHeaderOffsets.get(entry)).dataOffset;
			input.seek(dataOffset, SeekBegin);
			var data = input.read(entry.dataSize);
			if (!entry.compressed)
				return data;
			if (entry.fileSize == 0)
				return Bytes.alloc(0);
			return Reader.unzip({
				fileName: entry.fileName,
				fileSize: entry.fileSize,
				fileTime: entry.fileTime,
				compressed: true,
				dataSize: entry.dataSize,
				data: data,
				crc32: entry.crc32,
			});
		});
	}

	/**
		Reads and uncompresses the content of `entry`, which must be one of `entries`, and writes it to `output`.

		Unlike `read`, it works in chunks of `chunkSize` bytes, and never holds the whole content in memory.
		If the data turns out to be invalid, it throws after writing part of the content to `output`.
	**/
	public function readTo(entry:Entry, output:Output, chunkSize = 1 << 16):Void {
		if (!localHeaderOffsets.exists(entry))
			throw 'Entry ${entry.fileName} is not in $path';
		withInput(function(input) {
			var dataOffset = readLocalHeader(input, entry, localHeaderOffsets.get(entry)).dataOffset;
			input.seek(dataOffset, SeekBegin);
			var remaining = entry.dataSize;
			if (!entry.compressed) {
				var buffer = Bytes.alloc(chunkSize);
				while (remaining > 0) {
					var length = remaining < chunkSize ? remaining : chunkSize;
					input.readFullBytes(buffer, 0, length);
					output.writeFullBytes(buffer, 0, length);
					remaining -= length;
				}
				return null;
			}
			// the same as `read`, which does not check the compressed data of an empty entry
			if (entry.fileSize == 0)
				return null;

			var inflater = new Uncompress(-15);
			var invalid = 'Invalid compressed data for ${entry.fileName}';
			try {
				inflater.setFlushMode(SYNC);
				var src = Bytes.alloc(0);
				var srcPos = 0;
				var dst = Bytes.alloc(chunkSize);
				var written = 0;
				while (true) {
					if (srcPos == src.length && remaining > 0) {
						// `execute` uncompresses `src` up to its end, so it has to be exactly the data read
						src = input.read(remaining < chunkSize ? remaining : chunkSize);
						srcPos = 0;
						remaining -= src.length;
					}
					var result = inflater.execute(src, srcPos, dst, 0);
					srcPos += result.read;
					written += result.write;
					if (written > entry.fileSize)
						throw invalid;
					output.writeFullBytes(dst, 0, result.write);
					if (result.done)
						break;
					if (result.read == 0 && result.write == 0)
						throw invalid;
				}
				if (srcPos != src.length || remaining != 0 || written != entry.fileSize)
					throw invalid;
			} catch (e:Dynamic) {
				inflater.close();
				#if neko neko.Lib.rethrow(e); #else throw e; #end
			}
			inflater.close();
			return null;
		});
	}

	/**
		Throws an exception if the local file headers do not match the central directory.

		`haxe.zip.Reader` ignores the central directory and reads the local file headers one after another.
		This check makes sure that it would see the same entries, in the same order, as `entries`.
		Only the headers are read, not the data of the entries.
	**/
	public function verifyLocalHeaders():Void {
		withInput(function(input) {
			var expectedOffset = 0;
			for (entry in entries) {
				var offset = localHeaderOffsets.get(entry);
				if (offset != expectedOffset)
					throw 'Invalid zip: unexpected data before ${entry.fileName}';
				var header = readLocalHeader(input, entry, offset);
				if (header.flags & 8 == 0) {
					if (header.compressedSize != entry.dataSize || header.uncompressedSize != entry.fileSize)
						throw 'Invalid zip: sizes of ${entry.fileName} do not match the central directory';
					expectedOffset = header.dataOffset + entry.dataSize;
				} else {
					// haxe.zip.Reader can only find the end of a stored entry with the sizes in the local file header
					if (!entry.compressed && header.compressedSize != entry.dataSize)
						throw 'Invalid zip: stored entry ${entry.fileName} has no size in its local file header';
					// the sizes are in a data descriptor after the data, which may start with a signature
					input.seek(header.dataOffset + entry.dataSize, SeekBegin);
					var hasSignature = input.readInt32() == DATA_DESCRIPTOR;
					expectedOffset = header.dataOffset + entry.dataSize + (hasSignature ? 16 : 12);
				}
			}
			if (expectedOffset != centralDirectoryOffset)
				throw "Invalid zip: unexpected data before the central directory";
			return null;
		});
	}

	function withInput<T>(f:FileInput->T):T {
		var input = File.read(path, true);
		input.bigEndian = false;
		var result = try {
			f(input);
		} catch (e:Dynamic) {
			input.close();
			// rethrow the original value, e.g. a String, which is what callers and remoting clients expect
			#if neko neko.Lib.rethrow(e); #else throw e; #end
		}
		input.close();
		return result;
	}

	function readCentralDirectory(input:FileInput):Void {
		input.seek(0, SeekEnd);
		var fileSize = input.tell();
		if (fileSize < 0)
			throw "Zip files of 2GB or larger are not supported";

		// The end of central directory record is at the end of the file, followed by a comment of variable length.
		var tailSize = fileSize < END_OF_CENTRAL_DIRECTORY_SIZE + MAX_COMMENT_SIZE ? fileSize : END_OF_CENTRAL_DIRECTORY_SIZE + MAX_COMMENT_SIZE;
		var tailOffset = fileSize - tailSize;
		input.seek(tailOffset, SeekBegin);
		var tail = input.read(tailSize);
		// The comment may contain anything, including bytes that look like an end of central directory record.
		// The real record has a comment that ends at the end of the file,
		// and comes right after the central directory (unless it is a Zip64 archive).
		function isEndOfCentralDirectory(pos:Int) {
			if (tail.getInt32(pos) != END_OF_CENTRAL_DIRECTORY
				|| pos + END_OF_CENTRAL_DIRECTORY_SIZE + tail.getUInt16(pos + 20) != tailSize)
				return false;
			var size = tail.getInt32(pos + 12);
			var offset = tail.getInt32(pos + 16);
			return tail.getUInt16(pos + 10) == 0xFFFF || size == -1 || offset == -1
				|| offset + size == tailOffset + pos;
		}
		var eocd = tailSize - END_OF_CENTRAL_DIRECTORY_SIZE;
		while (eocd >= 0 && !isEndOfCentralDirectory(eocd))
			eocd--;
		if (eocd < 0)
			throw "Invalid zip: end of central directory not found";

		var diskNumber = tail.getUInt16(eocd + 4);
		var centralDirectoryDisk = tail.getUInt16(eocd + 6);
		var diskEntryCount = tail.getUInt16(eocd + 8);
		var entryCount = tail.getUInt16(eocd + 10);
		var centralDirectorySize = tail.getInt32(eocd + 12);
		centralDirectoryOffset = tail.getInt32(eocd + 16);
		if (entryCount == 0xFFFF || centralDirectorySize == -1 || centralDirectoryOffset == -1)
			throw "Zip64 is not supported";
		if (diskNumber != 0 || centralDirectoryDisk != 0 || diskEntryCount != entryCount)
			throw "Multi-disk zip is not supported";
		if (centralDirectorySize < 0 || centralDirectoryOffset < 0
			|| centralDirectoryOffset + centralDirectorySize > tailOffset + eocd)
			throw "Invalid zip: central directory out of bounds";

		input.seek(centralDirectoryOffset, SeekBegin);
		var cd = input.read(centralDirectorySize);
		var pos = 0;
		for (_ in 0...entryCount) {
			if (pos + CENTRAL_DIRECTORY_HEADER_SIZE > centralDirectorySize || cd.getInt32(pos) != CENTRAL_DIRECTORY_HEADER)
				throw "Invalid zip: bad central directory";
			var flags = cd.getUInt16(pos + 8);
			var compression = cd.getUInt16(pos + 10);
			var nameLength = cd.getUInt16(pos + 28);
			var extraLength = cd.getUInt16(pos + 30);
			var commentLength = cd.getUInt16(pos + 32);
			var next = pos + CENTRAL_DIRECTORY_HEADER_SIZE + nameLength + extraLength + commentLength;
			if (next > centralDirectorySize)
				throw "Invalid zip: bad central directory";
			var fileName = cd.getString(pos + CENTRAL_DIRECTORY_HEADER_SIZE, nameLength);

			// the same restrictions as haxe.zip.Reader
			if ((flags & 0xF7F1) != 0)
				throw "Unsupported flags " + flags;
			if (compression != 0 && compression != 8)
				throw "Unsupported compression " + compression;

			var compressedSize = cd.getInt32(pos + 20);
			var uncompressedSize = cd.getInt32(pos + 24);
			var localHeaderOffset = cd.getInt32(pos + 42);
			if (compressedSize < 0 || uncompressedSize < 0 || localHeaderOffset < 0
				|| localHeaderOffset + LOCAL_FILE_HEADER_SIZE > centralDirectoryOffset
				|| (compression == 0 && compressedSize != uncompressedSize))
				throw 'Invalid zip: bad central directory entry for $fileName';

			var extraFields = new List();
			if (flags & 0x800 != 0)
				extraFields.add(haxe.zip.Entry.ExtraField.FUtf8);
			var entry:Entry = {
				fileName: fileName,
				fileSize: uncompressedSize,
				fileTime: dosDate(cd.getUInt16(pos + 14), cd.getUInt16(pos + 12)),
				compressed: compression != 0,
				dataSize: compressedSize,
				data: null,
				crc32: cd.getInt32(pos + 16),
				extraFields: extraFields,
			};
			entries.add(entry);
			localHeaderOffsets.set(entry, localHeaderOffset);
			pos = next;
		}
	}

	/**
		Reads the local file header of `entry` at `offset`.
		Throws if it is not a local file header of an entry named `entry.fileName`.
	**/
	function readLocalHeader(input:FileInput, entry:Entry, offset:Int) {
		input.seek(offset, SeekBegin);
		var header = input.read(LOCAL_FILE_HEADER_SIZE);
		if (header.getInt32(0) != LOCAL_FILE_HEADER)
			throw 'Invalid zip: bad local file header for ${entry.fileName}';
		var nameLength = header.getUInt16(26);
		var extraLength = header.getUInt16(28);
		if (input.readString(nameLength) != entry.fileName)
			throw 'Invalid zip: local file header does not match the central directory for ${entry.fileName}';
		var dataOffset = offset + LOCAL_FILE_HEADER_SIZE + nameLength + extraLength;
		if (dataOffset + entry.dataSize > centralDirectoryOffset)
			throw 'Invalid zip: data of ${entry.fileName} out of bounds';
		return {
			flags: header.getUInt16(6),
			compressedSize: header.getInt32(18),
			uncompressedSize: header.getInt32(22),
			dataOffset: dataOffset,
		};
	}

	static function dosDate(date:Int, time:Int):Date {
		return new Date(
			(date >> 9) + 1980,
			((date >> 5) & 15) - 1,
			date & 31,
			(time >> 11) & 31,
			(time >> 5) & 63,
			(time & 31) << 1
		);
	}
}
