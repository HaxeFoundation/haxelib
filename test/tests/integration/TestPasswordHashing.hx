package tests.integration;

import haxe.crypto.Md5;
import haxelib.server.Hashing;
import haxelib.server.SiteDb;

class TestPasswordHashing extends IntegrationTests {

	override function setup() {
		super.setup();
		SiteDb.init();
	}

	override function tearDown() {
		SiteDb.cleanup();
		super.tearDown();
	}

	static function refresh() {
		sys.db.Manager.cleanup();
	}

	function testRegisterHashesPassword() {
		final r = haxelib(["register", bar.user, bar.email, bar.fullname, bar.pw, bar.pw]).result();
		assertSuccess(r);
		refresh();

		final barAccount = User.manager.search($name == bar.user).first();
		assertTrue(Hashing.verify(barAccount.pass2, Md5.encode(bar.pw)));
		assertFalse(Hashing.verify(barAccount.pass2, Md5.encode("wrong")));
	}

	function testLogin() {
		final r = haxelib(["register", bar.user, bar.email, bar.fullname, bar.pw, bar.pw]).result();
		assertSuccess(r);
		refresh();

		final wrongPassword = "wrong";
		final r = haxelib([
			"submit",
			Path.join([IntegrationTests.projectRoot, "test/libraries/libBar.zip"]),
			wrongPassword,
			wrongPassword,
			wrongPassword]).result();
		assertFail(r);

		final r = haxelib(["submit", Path.join([IntegrationTests.projectRoot, "test/libraries/libBar.zip"]), bar.pw]).result();
		assertSuccess(r);
	}

	function testUserWithoutHashCannotLogin() {
		final user = new User();
		user.name = bar.user;
		user.fullname = bar.fullname;
		user.email = bar.email;
		user.pass2 = null;
		user.insert();
		refresh();

		final r = haxelib([
			"submit",
			Path.join([IntegrationTests.projectRoot, "test/libraries/libBar.zip"]),
			bar.pw,
			bar.pw,
			bar.pw]).result();
		assertFail(r);
	}
}
