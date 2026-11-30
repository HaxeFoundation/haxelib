package website.api;

import haxe.io.Bytes;
import haxe.io.BytesOutput;
import haxe.io.Output;
import haxe.zip.Entry;
import haxelib.Data;
import haxelib.MetaData;
import haxelib.server.FileStorage;
import haxelib.server.Repo;
import haxelib.server.ZipFile;
import haxelib.server.Paths.*;
import ufront.api.UFApi;
import ufront.cache.UFCache;
import ufront.web.HttpError;
import haxe.ds.Option;
using tink.CoreApi;
using haxe.io.Path;

class ProjectApi extends UFApi {

	public static var cacheNames = {
		fileBytes: 'haxelib_zip_cache_file_content'
	};

	/**
		Files larger than this (uncompressed) are neither cached nor read into memory by `readFileFromZip`.
		The cache keeps each file in a row of a MySQL table, which has to fit in `max_allowed_packet`.
	**/
	public static inline var MAX_CACHED_FILE_SIZE = 1024 * 1024; // 1MB

	// TODO: inject the repo directory instead.
	@inject("scriptDirectory") public var scriptDir:String;
	@inject public var cacheCnx:UFCacheConnectionSync;

	/**
		Load the ProjectInfos for the given project.
		This contains basic metadata and is loaded from the database (though it is set via a haxelib.json file during project upload).
	**/
	public function projectInfo( projectName:String ):Outcome<ProjectInfos,Error> {
		try {
			var info = new Repo().infos(projectName);
			return Success( info );
		}
		catch ( e:Dynamic )  {
			var error =
				if ( #if (haxe_ver < 4.1) Std.is #else Std.isOfType #end(e, String) && StringTools.startsWith(e,"No such Project") ) HttpError.pageNotFound();
				else Error.withData('Failed to get info for project $projectName',e);
			return Failure( error );
		}
	}

	/**
		Read text content from a file in a project's zip file.
		Returns Success(Some(contents)) if the file was read successfully.
		Returns Success(None) if the file was not found in the zip file.
		Returns Failure if an error was encountered.
	**/
	public function readContentFromZip( projectName:String, version:String, filename:String, ?caseSensitive:Bool=true ):Outcome<Option<String>,Error> {
		return switch readFileFromZip( projectName, version, filename, caseSensitive ) {
			case Success(Some(Content(bytes))): Success( Some(bytes.toString()) );
			case Success(Some(Large(_, writeTo))):
				try {
					var output = new BytesOutput();
					writeTo( output );
					Success( Some(output.getBytes().toString()) );
				}
				catch ( e:Dynamic ) Failure( Error.withData('Failed to read $filename from $projectName ($version) zip: $e',e) );
			case Success(None): Success( None );
			case Failure(err): Failure( err );
		}
	}

	/**
		Read a file in a project's zip file.
		Returns Success(Some(Content(bytes))) with the content of the file, if it is no larger than `MAX_CACHED_FILE_SIZE`.
		Returns Success(Some(Large(size, writeTo))) without reading the file, if it is larger than that.
		Returns Success(None) if the file was not found in the zip file.
		Returns Failure if an error was encountered.

		This will use `this.cacheCnx` to cache the content of files that are not larger than `MAX_CACHED_FILE_SIZE`, to prevent us having to read the zip file each time.
	**/
	public function readFileFromZip( projectName:String, version:String, filename:String, ?caseSensitive:Bool=true ):Outcome<Option<ZipFileContent>,Error> {
		try {
			var cache = cacheCnx.getNamespaceSync( cacheNames.fileBytes );
			var cacheID = '$projectName:$version:$filename:$caseSensitive';
			switch cache.getSync( cacheID ) {
				case Success(bytes):
					return Success( bytes!=null ? Some(Content(bytes)) : None );
				case Failure(ENotInCache):
				case Failure(err):
					return Failure( Error.withData('Failed to read $filename from $projectName ($version) zip: $err',err) );
			}
			var zipFile = getZipFilePath( projectName, version );
			var content = FileStorage.instance.readFile( zipFile, function(path) {
				var zip = ZipFile.open( path );
				var entry = findEntry( zip, filename, caseSensitive );
				return
					if ( entry==null ) null;
					else if ( entry.fileSize > MAX_CACHED_FILE_SIZE ) Large( entry.fileSize, writeEntryTo.bind(zipFile, entry.fileName) );
					else Content( zip.read(entry) );
			});
			return switch content {
				case null:
					cache.setSync( cacheID, null ).sure();
					Success( None );
				case Content(bytes):
					cache.setSync( cacheID, bytes ).sure();
					Success( Some(content) );
				case Large(_):
					Success( Some(content) );
			}
		}
		catch ( e:Dynamic ) return Failure( Error.withData('Failed to read $filename from $projectName ($version) zip: $e',e) );
	}

	/**
		Get the path to the zip file (relative to the script directory).
	**/
	public function getZipFilePath( project:String, version:String ):String {
		return Path.join([REP_DIR_NAME, Data.fileName(project, version)]);
	}

	//
	// Private API
	//

	/** Find a file within a zip file. Will return null if the file was not found. **/
	static function findEntry( zip:ZipFile, filename:String, caseSensitive:Bool ):Null<Entry> {
		for( f in zip.entries ) {
			var sameName = f.fileName==filename || (caseSensitive==false && f.fileName.toLowerCase()==filename.toLowerCase());
			if ( sameName )
				return f;
		}
		return null;
	}

	/** Uncompress the file named `entryName` in `zipFile` to `output`, a chunk at a time. **/
	static function writeEntryTo( zipFile:String, entryName:String, output:Output ):Void {
		FileStorage.instance.readFile( zipFile, function(path) {
			var zip = ZipFile.open( path );
			var entry = findEntry( zip, entryName, true );
			if ( entry==null )
				throw '$entryName is not in $zipFile';
			zip.readTo( entry, output );
			return null;
		});
	}
}

/** The content of a file in a project's zip file. **/
enum ZipFileContent {
	/** The whole content of the file. **/
	Content( bytes:Bytes );
	/**
		A file larger than `ProjectApi.MAX_CACHED_FILE_SIZE`, which has not been read.
		`writeTo` uncompresses it to an output a chunk at a time, so that it is never held in memory as a whole.
	**/
	Large( size:Int, writeTo:Output->Void );
}
