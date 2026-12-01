package haxelib.server;

import sys.db.Mysql;
using Lambda;

/**
	Sets the password of a user, found by name (`USER_NAME`) or email (`USER_EMAIL`).

	`NEW_PASS_MD5` is the md5 hex digest of the new password, which is what the client sends as the password.
	It is hashed the same way as `Repo.setPassword` does and stored in `User.pass2`.

	The user and their projects are printed, and nothing is written until the operator confirms.

	Run it with `earthly +set-password ...`.
**/
class SetPassword {
	static function requireEnv(name:String):String {
		final v = Sys.getEnv(name);
		if (v == null || v == "")
			throw 'Missing environment variable $name';
		return v;
	}

	static function optionalEnv(name:String):Null<String> {
		final v = Sys.getEnv(name);
		return v == null || v == "" ? null : v;
	}

	static function exit(code:Int):Void {
		// Sys.exit doesn't flush stdout on neko.
		Sys.stdout().flush();
		Sys.exit(code);
	}

	static function confirm(question:String):Bool {
		Sys.print('$question [y/N] ');
		final answer = try Sys.stdin().readLine() catch (_:haxe.io.Eof) null;
		return answer != null && switch (StringTools.trim(answer).toLowerCase()) {
			case "y" | "yes": true;
			case _: false;
		}
	}

	static function main() {
		final userName = optionalEnv("USER_NAME");
		final userEmail = optionalEnv("USER_EMAIL");
		if ((userName == null) == (userEmail == null))
			throw "Specify exactly one of USER_NAME and USER_EMAIL";

		final passMd5Input = StringTools.trim(requireEnv("NEW_PASS_MD5"));
		if (!~/^[0-9a-fA-F]{32}$/.match(passMd5Input))
			throw "NEW_PASS_MD5 should be the md5 hex digest (32 hex characters) of the new password";
		// haxe.crypto.Md5.encode, which the client uses, gives lowercase hex.
		final passMd5 = passMd5Input.toLowerCase();

		final cnx = Mysql.connect({
			host: requireEnv("HAXELIB_DB_HOST"),
			port: Std.parseInt(requireEnv("HAXELIB_DB_PORT")),
			database: requireEnv("HAXELIB_DB_NAME"),
			user: requireEnv("HAXELIB_DB_USER"),
			pass: requireEnv("HAXELIB_DB_PASS"),
			socket: null
		});

		final condition = userName != null ? "name = " + cnx.quote(userName) : "email = " + cnx.quote(userEmail);
		final users:Array<{id:Int, name:String, fullname:String, email:String, pass2:Null<String>}> =
			cnx.request("SELECT id, name, fullname, email, pass2 FROM User WHERE " + condition + " ORDER BY id")
				.results()
				.array();

		function printUser(u:{id:Int, name:String, fullname:String, email:String, pass2:Null<String>}) {
			Sys.println('User #${u.id}');
			Sys.println('  name:     ${u.name}');
			Sys.println('  fullname: ${u.fullname}');
			Sys.println('  email:    ${u.email}');
			Sys.println('  password: ${u.pass2 == null ? "not set" : "set"}');
		}

		final user = switch (users) {
			case []:
				cnx.close();
				throw 'No user found with ${userName != null ? 'name "$userName"' : 'email "$userEmail"'}.';
			case [user]:
				user;
			case _:
				for (u in users)
					printUser(u);
				cnx.close();
				throw '${users.length} users match; nothing was written. Use USER_NAME to pick one.';
		}

		final projects:Array<{name:String, owner:Int}> = cnx.request(
			"SELECT p.name, p.owner FROM Project p"
			+ " WHERE p.owner = " + user.id
			+ " OR p.id IN (SELECT d.project FROM Developer d WHERE d.user = " + user.id + ")"
			+ " ORDER BY p.name"
		).results().array();

		printUser(user);
		Sys.println('  projects: ${projects.length}');
		for (p in projects)
			Sys.println('    ${p.name}${p.owner == user.id ? " (owner)" : " (developer)"}');

		if (!confirm('Set the password of user #${user.id} (${user.name})?')) {
			cnx.close();
			Sys.println("Cancelled; nothing was written.");
			exit(1);
		}

		final hash = Hashing.hash(passMd5, Hashing.generateSalt());
		if (!Hashing.verify(hash, passMd5))
			throw "Generated hash does not verify; nothing was written.";

		cnx.startTransaction();
		try {
			final current = cnx.request("SELECT id FROM User WHERE id = " + user.id + " FOR UPDATE").next();
			if (current == null)
				throw 'User #${user.id} no longer exists; nothing was written.';
			cnx.request("UPDATE User SET pass2 = " + cnx.quote(hash) + " WHERE id = " + user.id);
			final stored:Null<String> = cnx.request("SELECT pass2 FROM User WHERE id = " + user.id).getResult(0);
			if (stored != hash)
				throw "The stored hash differs from the one written; rolled back.";
			cnx.commit();
		} catch (e) {
			cnx.rollback();
			cnx.close();
			throw e;
		}
		cnx.close();

		Sys.println('Password of user #${user.id} (${user.name}) updated.');
	}
}
