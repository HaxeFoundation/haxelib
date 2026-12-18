/*
 * Copyright (C)2005-2016 Haxe Foundation
 *
 * Permission is hereby granted, free of charge, to any person obtaining a
 * copy of this software and associated documentation files (the "Software"),
 * to deal in the Software without restriction, including without limitation
 * the rights to use, copy, modify, merge, publish, distribute, sublicense,
 * and/or sell copies of the Software, and to permit persons to whom the
 * Software is furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in
 * all copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
 * FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
 * DEALINGS IN THE SOFTWARE.
 */
package haxelib.server;

import haxe.io.*;
import sys.io.*;
import sys.*;
import sys.db.*;

import haxelib.Data;
import haxelib.MetaData;
import haxelib.SemVer;
import haxelib.server.Paths.*;
import haxelib.server.SiteDb;
import haxelib.server.FileStorage;

using StringTools;

class Repo implements SiteApi {

	#if neko
	static function run() {
		FileSystem.createDirectory(TMP_DIR);

		var ctx = new haxe.remoting.Context();
		ctx.addObject("api", new Repo());

		if( haxe.remoting.HttpConnection.handleRequest(ctx) )
			return;
		else
			throw "Invalid remoting call";
	}
	#end

	public function new() {}

	public function search( word : String ) : List<{ id : Int, name : String }> {
		return Project.containing(word);
	}

	public function infos( project : String ) : ProjectInfos {
		var p = Project.manager.select($name == project);
		if( p == null )
			throw "No such Project : "+project;
		var vl = Version.manager.search($project == p.id);

		var sumDownloads = function(version:Version, total:Int) return total += version.downloads;
		var totalDownloads = Lambda.fold(vl, sumDownloads, 0);

		return {
			name : p.name,
			curversion : if( p.versionObj == null ) null else p.versionObj.toSemver(),
			desc : p.description,
			versions:
				[for ( v in vl ) {
					name : v.toSemver(),
					comments : v.comments,
					downloads : v.downloads,
					date : v.date
				}],
			owner : p.ownerObj.name,
			contributors : [for (d in Developer.manager.search( $project==p.id)) {name: d.userObj.name, fullname: d.userObj.fullname}],
			website : p.website,
			license : p.license, // TODO: Is there a downstream API consumer that depends on this being an enum?
			downloads : totalDownloads,
			tags : Tag.manager.search($project == p.id).map(function(t) return t.tag),
		};
	}

	public function getLatestVersion( project : String ) : SemVer {
		var p = Project.manager.select($name == project);
		if( p == null )
			throw "No such Project : "+project;

		var vl = Version.manager.unsafeObjects('SELECT * FROM Version WHERE project = ${p.id} ORDER BY major DESC, minor DESC, patch DESC, ifnull(preview, 100) DESC, previewNum DESC LIMIT 1', false);
		return vl.first().toSemver();
	}

	public function user( name : String ) : UserInfos {
		var u = User.manager.search($name == name).first();
		if( u == null )
			throw "No such user : "+name;
		var pl = Project.manager.search($owner == u.id);
		var projects = new Array();
		for( p in pl )
			projects.push(p.name);
		return {
			name : u.name,
			fullname : u.fullname,
			email : "(private)",
			projects : projects,
		};
	}

	static inline function setPassword(user:User, password:String) {
		final salt = Hashing.generateSalt();
		user.pass2 = Hashing.hash(password, salt);
	}

	public function register( name : String, pass : String, mail : String, fullname : String ) : Void {
		SiteDb.assertWritable();
		if( name.length < 3 )
			throw "User name must be at least 3 characters";
		if( !Data.alphanum.match(name) )
			throw "Invalid user name, please use alphanumeric characters";
		if( User.manager.count($name == name) > 0 )
			throw 'User name "$name" is already taken';

		// spam filter
		if( mail.endsWith("@id123.uno") )
			throw 'Leave us alone';

		var u = new User();
		u.name = name;
		u.email = mail;
		u.fullname = fullname;
		setPassword(u,pass);
		u.insert();
	}

	public function isNewUser( name : String ) : Bool {
		return User.manager.select($name == name) == null;
	}

	public function checkDeveloper( prj : String, user : String ) : Void {
		var p = Project.manager.search({ name : prj }).first();
		if( p == null )
			return;
		for( d in Developer.manager.search({ project : p.id }) )
			if( d.userObj.name == user )
				return;
		throw "User '"+user+"' is not a developer of project '"+prj+"'";
	}

	static function verifyPassword(user:User, password:String):Bool {
		if (user.pass2 == null) {
			// compute dummy hash to prevent time based attacks
			Hashing.verify(Hashing.DUMMY_HASH, password);
			return false;
		}
		return Hashing.verify(user.pass2, password);
	}

	public function checkPassword( user : String, pass : String ) : Bool {
		final u = User.manager.search({ name : user }).first();
		return u != null && verifyPassword(u, pass);
	}

	public function getSubmitId() : String {
		SiteDb.assertWritable();
		return Std.string(Std.random(100000000));
	}

	public function checkDependencies(dependencies:Dependencies) : Void {
		for (dependency in dependencies.getNames()) {
			var project = Project.manager.select($name == dependency);
			if (project == null) {
				throw 'Library $dependency does not exist';
			}
			var version = Reflect.field(dependencies, dependency);
			if (version == '')
				continue;
			var hasVersion = false;
			for (versionObject in Version.manager.search($project == project.id)) {
				if (versionObject.name == version) {
					hasVersion = true;
				}
			}
			if (!hasVersion) {
				throw 'Library $dependency does not have version $version';
			}
		}
	}

	public function processSubmit( id : String, user : String, pass : String ) : String {
		SiteDb.assertWritable();
		neko.Web.logMessage("processSubmit " + id);
		var tmpFile = Path.join([TMP_DIR_NAME, Std.parseInt(id)+".tmp"]);
		return FileStorage.instance.readFile(
			tmpFile,
			function(path):String {
				var fileStat = try sys.FileSystem.stat(path) catch ( e :Dynamic ) throw "Invalid file id #"+id;
				neko.Web.logMessage("processSubmit " + id + " " + path + " " + fileStat.size);
				// only the central directory is read into memory, entries are read on demand
				var zip = ZipFile.open(path);
				// clients read the local file headers, so make sure they agree with the central directory
				zip.verifyLocalHeaders();
				neko.Web.logMessage("processSubmit " + id + " zip opened");

				var infos = Data.readDataFromZip(zip.entries, CheckData, zip.read);
				neko.Web.logMessage("processSubmit " + id + " readDataFromZip completed");

				Data.checkDisallowedFiles(zip.entries);
				Data.checkClassPath(zip.entries, infos);
				Data.checkDocumentation(zip.entries, infos, zip.read);

				neko.Web.logMessage("processSubmit " + id + " metadata validation completed");

				checkDependencies(infos.dependencies);

				Manager.cnx.startTransaction();

				var u = User.manager.search({ name : user }).first();
				if( u == null || !verifyPassword(u,pass) ) {
					Manager.cnx.rollback();
					throw "Invalid username or password";
				}

				// spam filter
				if( infos.url.endsWith(".eu.org") ) {
					Manager.cnx.rollback();
					throw "Leave us alone";
				}

				var devs = infos.contributors.map(function(user) {
					var u = User.manager.search({ name : user }).first();
					if( u == null ) {
						Manager.cnx.rollback();
						throw "Unknown user '"+user+"'";
					}
					return u;
				});

				var tags = Lambda.array(infos.tags);
				tags.sort(Reflect.compare);

				var p = Project.manager.search({ name : infos.name }).first();

				// create project if needed
				if( p == null ) {
					if( devs[0].name != user ) {
						Manager.cnx.rollback();
						throw 'A new project should be submitted by its owner, which is the first user in the contributors field (${devs[0].name})';
					}

					p = new Project();
					p.name = infos.name;
					p.description = infos.description;
					p.website = infos.url;
					p.license = infos.license; // FUTURE: reject legacy licenses when uploading new libs
					p.ownerObj = u;
					p.insert();
					for( u in devs ) {
						var d = new Developer();
						d.userObj = u;
						d.projectObj = p;
						d.insert();
					}
					for( tag in tags ) {
						var t = new Tag();
						t.tag = tag;
						t.projectObj = p;
						t.insert();
					}
				}

				// check submit rights
				var pdevs = Developer.manager.search({ project : p.id });
				var isdev = false;
				for( d in pdevs )
					if( d.userObj.id == u.id ) {
						isdev = true;
						break;
					}
				if( !isdev ) {
					Manager.cnx.rollback();
					throw "You are not a developer of this project";
				}

				var otags = Tag.manager.search({ project : p.id });
				var curtags = otags.map(function(t) return t.tag).join(":");

				var ownerChanged = devs[0].id != p.ownerObj.id;
				var devsChanged = (pdevs.length != devs.length);
				if (!devsChanged) { // same length, check whether elements are the same
					for (d in pdevs) {
						var exists = Lambda.exists(devs, function(u) return u.id == d.userObj.id);
						if (!exists) {
							devsChanged = true;
							break;
						}
					}
				}

				// update public infos
				if( ownerChanged || devsChanged || infos.description != p.description || p.website != infos.url || p.license != infos.license || tags.join(":") != curtags ) {
					if( u.id != p.ownerObj.id ) {
						Manager.cnx.rollback();
						throw "Only project owner can modify project infos";
					}
					p.description = infos.description;
					p.website = infos.url;
					p.license = infos.license;
					if( ownerChanged ) {
						p.ownerObj = devs[0];
					}
					p.update();
					if( devsChanged ) {
						for( d in pdevs )
							d.delete();
						for( u in devs ) {
							var d = new Developer();
							d.userObj = u;
							d.projectObj = p;
							d.insert();
						}
					}
					if( tags.join(":") != curtags ) {
						for( t in otags )
							t.delete();
						for( tag in tags ) {
							var t = new Tag();
							t.tag = tag;
							t.projectObj = p;
							t.insert();
						}
					}
				}

				// look for current version
				var current = null;
				for( v in Version.manager.search({ project : p.id }) )
					if( v.name == infos.version ) {
						current = v;
						break;
					}

				// update documentation
				var doc = null;
				var docXML = Data.readDoc(zip.entries, zip.read);
				if( docXML != null ) {
					try {
						var p = new haxe.rtti.XmlParser();
						p.process(Xml.parse(docXML).firstElement(),null);
						p.sort();
						var roots = new Array();
						for( x in p.root )
							switch( x ) {
							case TPackage(name,_,_):
								switch( name ) {
								case "flash","sys","cs","java","haxe","js","neko","cpp","php","python": // don't include haXe core types
								default: roots.push(x);
								}
							default:
								// don't include haXe root types
							}
						var s = new haxe.Serializer();
						s.useEnumIndex = true;
						s.useCache = true;
						s.serialize(roots);
						doc = s.toString();
					} catch ( e:Dynamic ) {
						// If documentation can't be generated, ignore it.
					}
				}

				// update file
				var fileName = Data.fileName(p.name, infos.version);

				// directly upload the file to bucket with rclone instead of going through s3fs and minio
				// https://github.com/HaxeFoundation/haxelib/issues/589
				var storage = switch [Sys.getEnv("HAXELIB_S3BUCKET"), Sys.getEnv("AWS_DEFAULT_REGION"), Sys.getEnv("HAXELIB_S3BUCKET_ENDPOINT")] {
					case [null, _, _] | [_, null, _] | [_, _, null]:
						neko.Web.logMessage('using FileStorage.instance');
						FileStorage.instance;
					case [bucket, region, endpoint]:
						neko.Web.logMessage('using S3FileStorage with bucket $bucket in ${region} ${endpoint}');
						new haxelib.server.FileStorage.S3FileStorage(Paths.CWD, bucket, region, endpoint, Sys.getEnv("HAXELIB_S3BUCKET_FORCE_PATH_STYLE") == "true");
				}
				storage.importFile(path, Path.join([Paths.REP_DIR_NAME, fileName]), true);
				storage.deleteFile(tmpFile);

				var semVer = SemVer.ofString(infos.version);

				// update existing version
				if( current != null ) {
					current.documentation = doc;
					current.comments = infos.releasenote;
					current.update();
					Manager.cnx.commit();
					return "Version "+current.name+" (id#"+current.id+") updated";
				}

				// add new version
				var v = new Version();
				v.projectObj = p;
				v.major = semVer.major;
				v.minor = semVer.minor;
				v.patch = semVer.patch;
				v.preview = semVer.preview;
				v.previewNum = semVer.previewNum;

				v.comments = infos.releasenote;
				v.downloads = 0;
				v.date = Date.now().toString();
				v.documentation = doc;
				v.insert();

				// p.versionObj is the one shown on the website
				if (p.versionObj == null || p.versionObj.toSemver() < v.toSemver()) {
					p.versionObj = v;
				}

				p.update();
				Manager.cnx.commit();
				return "Version " + v.toSemver() + " (id#" + v.id + ") added";
			}
		);
	}

	public function postInstall( project : String, version : String ) {
		if (SiteDb.READ_ONLY)
			return; // skip silently instead of failing
		var p = Project.manager.select($name == project);
		if( p == null )
			throw "No such Project : " + project;

		var version = SemVer.ofString(version);
		// don't use macro select because of
		// https://github.com/HaxeFoundation/haxe/issues/4931
		// and https://github.com/HaxeFoundation/haxe/issues/4932
		var v = Version.manager.dynamicSearch({
			project: p.id,
			major: version.major,
			minor: version.minor,
			patch: version.patch,
			preview: if (version.preview == null) null else version.preview.getIndex(),
			previewNum: version.previewNum
		}).first();

		if( v == null )
			throw "No such Version : " + version;
		v.downloads++;
		v.update();
		p.downloads++;
		p.update();
	}

	#if neko
	static function main() {
		var error = null;
		SiteDb.init();
		try {
			run();
		} catch( e : Dynamic ) {
			error = { e : e };
		}
		SiteDb.cleanup();
		if( error != null )
			neko.Lib.rethrow(error.e);
	}
	#end

}
