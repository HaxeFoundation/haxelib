package haxelib.server;

import sys.db.Mysql;

/**
	Fills in `User.pass2` for every user that doesn't have it yet.

	`User.pass` holds what the client sends as the password (an md5 of it),
	so hashing it gives the same result as `Repo.verifyPassword` rehashing it on login.

	Run it with `earthly +backfill-pass2 ...`.

	Each user is updated in its own transaction, so the program can be stopped and run again.
	A user that got `pass2` in the meantime (e.g. by logging in) is left untouched.
**/
class BackfillPass2 {
	static function requireEnv(name:String):String {
		final v = Sys.getEnv(name);
		if (v == null || v == "")
			throw 'Missing environment variable $name';
		return v;
	}

	static function main() {
		final dryRun = switch (Sys.getEnv("DRY_RUN")) {
			case "false": false;
			case "true" | null: true;
			case v: throw 'DRY_RUN should be "true" or "false", but got "$v"';
		}

		final cnx = Mysql.connect({
			host: requireEnv("HAXELIB_DB_HOST"),
			port: Std.parseInt(requireEnv("HAXELIB_DB_PORT")),
			database: requireEnv("HAXELIB_DB_NAME"),
			user: requireEnv("HAXELIB_DB_USER"),
			pass: requireEnv("HAXELIB_DB_PASS"),
			socket: null
		});

		final users:Array<{id:Int, name:String, pass:Null<String>}> = Lambda.array(
			cnx.request("SELECT id, name, pass FROM User WHERE pass2 IS NULL ORDER BY id").results()
		);
		final total = cnx.request("SELECT COUNT(*) FROM User").getIntResult(0);
		Sys.println('${users.length} of $total users have no pass2.');

		var updated = 0;
		var skipped = 0;
		var changedMeanwhile = 0;
		final startTime = Sys.time();

		for (i => u in users) {
			if (u.pass == null || u.pass == "") {
				// Hashing it would make the empty string a valid password.
				Sys.println('Skipping user #${u.id} (${u.name}): empty pass.');
				skipped++;
			} else if (!dryRun) {
				// Hash before taking the lock, so a concurrent login isn't kept waiting on argon2.
				final hash = Hashing.hash(u.pass, Hashing.generateSalt());
				if (!Hashing.verify(hash, u.pass))
					throw 'Generated hash for user #${u.id} (${u.name}) does not verify; nothing written for this user.';

				// Lock the row like `Repo.checkPassword` does (record-macros adds FOR UPDATE),
				// so the server can't set pass2 between our check and our update.
				cnx.startTransaction();
				try {
					final current:Null<{pass:Null<String>, pass2:Null<String>}> =
						cnx.request("SELECT pass, pass2 FROM User WHERE id = " + u.id + " FOR UPDATE").next();
					if (current == null || current.pass2 != null || current.pass != u.pass) {
						changedMeanwhile++;
					} else {
						cnx.request("UPDATE User SET pass2 = " + cnx.quote(hash) + " WHERE id = " + u.id);
						updated++;
					}
					cnx.commit();
				} catch (e) {
					cnx.rollback();
					throw e;
				}
			}

			if ((i + 1) % 100 == 0 || i + 1 == users.length) {
				final elapsed = Sys.time() - startTime;
				Sys.println('${i + 1}/${users.length} processed (${Math.round(elapsed)}s)');
			}
		}

		final remaining = cnx.request("SELECT COUNT(*) FROM User WHERE pass2 IS NULL").getIntResult(0);
		cnx.close();

		if (dryRun) {
			Sys.println('Dry run: would update ${users.length - skipped} users, skip $skipped. Nothing was written.');
		} else {
			Sys.println('Updated $updated users, skipped $skipped, $changedMeanwhile changed by someone else meanwhile.');
		}
		Sys.println('$remaining users have no pass2 now.');
	}
}
