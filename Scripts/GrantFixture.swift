import AppKit
let app = NSApplication.shared
app.setActivationPolicy(.regular)
DispatchQueue.main.async { do {
let dir = FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("Lab")
try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
let file = dir.appendingPathComponent("access")
print("build",Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion")!,dir.path)
if CommandLine.arguments.last == "grant" {
 let panel = NSOpenPanel()
 panel.canChooseDirectories=true; panel.canChooseFiles=false
 panel.title="Prueba aislada de Luma"; panel.prompt="Autorizar prueba"
 panel.directoryURL=URL(fileURLWithPath:CommandLine.arguments[1])
 app.activate(ignoringOtherApps:true)
 guard panel.runModal() == .OK, let url=panel.url,url.path == CommandLine.arguments[1] else {exit(4)}
 try url.bookmarkData(options:.withSecurityScope,includingResourceValuesForKeys:nil,relativeTo:nil).write(to:file)
}
do {
 var stale=false
 let url=try URL(resolvingBookmarkData:Data(contentsOf:file),options:[.withSecurityScope,.withoutUI],relativeTo:nil,bookmarkDataIsStale:&stale)
 let active=url.startAccessingSecurityScopedResource()
 print("active",active,"stale",stale,"bytes",try Data(contentsOf:url.appendingPathComponent("sample.png")).count)
 if active {url.stopAccessingSecurityScopedResource()}
} catch {print("failure",error);exit(1)}

exit(0)
} catch {print(error);exit(2)} }
app.run()
