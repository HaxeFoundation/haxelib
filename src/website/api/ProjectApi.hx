package website.api;

import haxe.io.Bytes;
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
		// This is the same as readBytesFromZip, but we transform the result to turn Bytes into a String.
		return readBytesFromZip( projectName, version, filename, caseSensitive ).map(function (outcome) return switch outcome {
			case Some(bytes): Some( bytes.toString() );
			case None: None;
		});
	}

	/**
		Read the raw bytes from a file in a project's zip file.
		Returns Success(Some(bytes)) if the file was read successfully.
		Returns Success(None) if the file was not found in the zip file.
		Returns Failure if an error was encountered.

		This will use `this.cacheCnx` to cache results, to prevent us having to read the zip file each time.
	**/
	public function readBytesFromZip( projectName:String, version:String, filename:String, ?caseSensitive:Bool=true ):Outcome<Option<Bytes>,Error> {
		try {
			var cache = cacheCnx.getNamespaceSync( cacheNames.fileBytes );
			var bytes = cache.getOrSetSync( '$projectName:$version:$filename:$caseSensitive', function() {
				return FileStorage.instance.readFile(
					getZipFilePath( projectName, version ),
					function(path) return getBytesFromFile( ZipFile.open(path), filename, caseSensitive )
				);
			}).sure();
			return
				if ( bytes!=null ) Success( Some(bytes) );
				else Success( None );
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

	/** Attempt to extract the bytes of a file within a zip file. Will return null if the file was not found. **/
	function getBytesFromFile( zip:ZipFile, filename:String, caseSensitive:Bool ):Null<Bytes> {
		for( f in zip.entries ) {
			var sameName = f.fileName==filename || (caseSensitive==false && f.fileName.toLowerCase()==filename.toLowerCase());
			if ( sameName )
				return zip.read( f );
		}
		return null;
	}
}
