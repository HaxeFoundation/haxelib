package website.result;

import haxe.io.Bytes;
import haxe.io.Output;
import ufront.core.AsyncTools;
import ufront.web.context.ActionContext;
import ufront.web.result.FileResult;

/**
	An `ActionResult` that writes a file to the client response a chunk at a time.

	`BytesResult` needs all of the file in memory, and the response collects another copy of it before it is sent.
	This sends the status and the headers first, and then prints each chunk to the client as soon as `writeTo` writes it.
	If `writeTo` throws after writing some of the file, the client gets fewer bytes than the `Content-Length` header says.
**/
class StreamResult extends FileResult {
	/** Writes the content of the file to an output. **/
	public var writeTo:Output->Void;

	/** The size of the file in bytes, which is sent as the `Content-Length` header. **/
	public var size:Int;

	/**
		@param writeTo Writes the content of the file to the given output.
		@param size The size of the file in bytes.
		@param contentType The content type to specify. If not specified, it will be guessed from `fileDownloadName`.
		@param fileDownloadName The name of the file download. If set, it will force a download dialogue on the client.
	**/
	public function new(writeTo:Output->Void, size:Int, ?contentType:String, ?fileDownloadName:String) {
		super(contentType, fileDownloadName);
		this.writeTo = writeTo;
		this.size = size;
	}

	override function executeResult(actionContext:ActionContext) {
		super.executeResult(actionContext);
		var response = actionContext.httpContext.response;
		response.setHeader("Content-Length", Std.string(size));
		response.flush();
		writeTo(new PrintOutput());
		return SurpriseTools.success();
	}
}

/** Prints the bytes written to it to the client response. **/
private class PrintOutput extends Output {
	public function new() {}

	override function writeByte(c:Int):Void {
		var b = Bytes.alloc(1);
		b.set(0, c);
		writeBytes(b, 0, 1);
	}

	override function writeBytes(b:Bytes, pos:Int, len:Int):Int {
		// a String on Neko is a sequence of bytes, so this prints binary content as it is
		Sys.print(b.getString(pos, len));
		return len;
	}
}
