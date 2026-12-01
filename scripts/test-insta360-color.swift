import Foundation
import Darwin
@main struct Tests {
 static func le(_ v: UInt64) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: v >> ($0*8)) }) }
 static func vi(_ value: UInt64) -> Data {
  var v=value, d=Data(); repeat { let b=UInt8(v&127);v >>= 7;d.append(b | (v == 0 ? 0 : 128)) } while v != 0;return d
 }
 static func text(_ tag: Int,_ s: String) -> Data { blob(tag,Data(s.utf8)) }
 static func blob(_ tag: Int,_ d: Data) -> Data { vi(UInt64(tag*8+2))+vi(UInt64(d.count))+d }
 static func scalar(_ tag: Int,_ v: UInt64) -> Data { vi(UInt64(tag*8))+vi(v) }
 static func desc(_ id: UInt8,_ n: Int,_ format: UInt8 = 1) -> Data { Data([format,id])+le(UInt64(n)) }
 static func footer(_ n: Int,_ version: UInt64 = 3) -> Data { Data(repeating:0,count:32)+le(UInt64(n))+le(version)+Data("8db42d694ccc418790edff439fe026bf".utf8) }
 static func sequential(_ samples: [Data]) -> Data {
  let body=samples.map { $0+desc(1,$0.count) }.reduce(Data(),+);return body+footer(body.count+72)
 }
 static func indexed(_ samples: [Data], duplicate: Bool=false, overlap: Bool=false) -> Data {
  let body=samples.reduce(Data(),+);var table=Data(),offset=0
  for (i,d) in samples.enumerated() { table += Data([duplicate ? 1 : UInt8(i+1),1])+le(UInt64(d.count))+le(UInt64(overlap ? 0 : offset));offset += d.count }
  let all=body+table+desc(0,table.count,0);return all+footer(all.count+72)
 }
 static func main() throws {
  let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at:url) }
  var count=0
  func check(_ b: Bool,_ name: String) { precondition(b,name);count += 1 }
  func read(_ d: Data,_ limits: Insta360ColorMetadata.Limits = .init()) throws -> Insta360ColorMetadata.Result { try d.write(to:url);return try Insta360ColorMetadata.read(url,limits:limits) }
  for gamma in ["I_Log","standard"] {
   for d in [sequential([text(22,gamma)]),indexed([text(22,gamma)])] {
    let r=try read(d);check(r.complete && r.consensusMode == (gamma == "I_Log" ? "I-Log" : "Standard"),"gamma/layout")
   }
  }
  for n in UInt64(0)...4 {
   let r=try read(sequential([blob(212,scalar(8,n))+scalar(205,n)]))
   check(r.complete && r.observations.count == 2,"enum presence")
   check(r.observations.first?.number == n,"raw enum")
  }
  check(try read(sequential([Data()])).observations.isEmpty,"absent no proto3 default")
  check(try read(sequential([text(22,"future")])).consensusMode == nil,"unknown gamma")
  check(try read(sequential([scalar(205,999)])).observations.first?.normalized == nil,"unknown space")
  check(try read(sequential([text(22,"I_Log")+blob(212,scalar(8,1))])).conflicting,"gamma mode conflict")
  check(try read(sequential([text(22,"I_Log"),text(22,"standard")])).conflicting,"multiple metadata")
  let signalSpaceConflict = try read(sequential([text(22,"standard"),scalar(205,1),scalar(205,2)]))
  check(signalSpaceConflict.complete && signalSpaceConflict.conflicting && !signalSpaceConflict.captureConflicting,
        "signal-space conflict remains diagnostic")
  check(signalSpaceConflict.consensusMode == "Standard","signal-space conflict does not veto Capture")
  let cameraConflict = try read(sequential([text(22,"standard"),text(2,"Ace Pro 2"),text(2,"other camera")]))
  check(cameraConflict.complete && cameraConflict.conflicting && !cameraConflict.captureConflicting,
        "camera conflict remains diagnostic")
  check(cameraConflict.consensusMode == "Standard","camera conflict does not veto Capture")
  let captureConflict = try read(sequential([text(22,"standard"),blob(212,scalar(8,2))]))
  check(captureConflict.complete && captureConflict.conflicting && captureConflict.captureConflicting,
        "gamma and ColorMode disagreement")
  check(captureConflict.consensusMode == nil,"Capture disagreement has no consensus")
  let nulPadded = try read(sequential([text(22,"standard\u{0}")]))
  check(nulPadded.observations.first?.text == "standard\u{0}" && nulPadded.observations.first?.bytes.last == 0,
        "terminal NUL preserved raw")
  check(nulPadded.consensusMode == "Standard","terminal NUL ignored for normalization")
  check(try read(indexed([text(22,"I_Log"),Data()],duplicate:true)).failure != nil,"index duplicate")
  check(try read(indexed([text(22,"I_Log"),Data([1])],overlap:true)).failure != nil,"index overlap")
  var bad=indexed([text(22,"I_Log")]);bad[bad.count-72-6-4]=255
  check(try read(bad).failure != nil,"index bounds")
  for d in [Data(),Data(repeating:0,count:80),Data(sequential([text(22,"I_Log")]).dropLast())] {
   check(try read(d).consensusMode == nil,"no footer")
  }
  var badSize=sequential([text(22,"I_Log")]);badSize.replaceSubrange(badSize.count-40..<badSize.count-36,with:le(UInt64.max))
  check(try read(badSize).failure != nil,"trailer size")
  let body=text(22,"I_Log")+desc(1,text(22,"I_Log").count)
  check(try read(body+footer(body.count+72,99)).failure != nil,"unsupported version")
  for p in [Data([0]),Data([0x80]),Data(repeating:255,count:10),Data([0x0b]),Data([0x0a,100,0]),Data([0x09,0]),blob(212,Data([0x80]))] {
   check(try read(sequential([p])).failure != nil,"protobuf malformed")
  }
  let partial=try read(sequential([text(22,"I_Log")+Data([0x80])]))
  check(!partial.complete && partial.observations.count == 1 && partial.consensusMode == nil,"partial protobuf")
  let broken=Data([1,1,255,255,255,255])+text(22,"I_Log")+desc(1,text(22,"I_Log").count)
  let old=try read(broken+footer(broken.count+72))
  check(old.observations.count == 1 && !old.complete,"older malformed descriptor retains observation")
  var l=Insta360ColorMetadata.Limits();l.bytes=72
  check(try read(sequential([text(22,"I_Log")]),l).failure != nil,"read budget")
  l = .init();l.metadataBytes=2
  check(try read(sequential([text(22,"I_Log")]),l).failure != nil,"metadata limit")
  l = .init();l.records=1
  check(try read(sequential([text(22,"standard"),text(22,"I_Log")]),l).observations.count == 1,"record budget partial")
  l = .init();l.fields=1
  check(try read(sequential([text(22,"I_Log")+scalar(205,1)]),l).observations.count == 1,"fields budget partial")
  let same=try read(sequential([text(22,"I_Log"),text(22,"I_Log")]))
  check(same.complete && same.observations.count == 2 && !same.conflicting,"agreeing duplicates")
  check(try read(sequential([scalar(205,4)+blob(212,scalar(8,3))])).consensusMode == "Dolby","Dolby mode retained separately")
  check(try read(sequential([text(2,"Insta360 X5")+text(3,"test-fw")])).observations.count == 2,"model firmware diagnostics")
  check(try read(sequential([text(22,"I_Log")+blob(999,Data(repeating:255,count:100))])).consensusMode == "I-Log","opaque fields skipped")
  let json=Data("{}".utf8);let jbody=json+desc(1,json.count,2)
  check(try read(jbody+footer(jbody.count+72)).failure != nil,"JSON unsupported")
  // Indexed slots need no trailing per-record descriptor.
  let meta=text(22,"standard"),padding=Data(repeating:0,count:4096)
  let entry=Data([1,1])+le(UInt64(meta.count))+le(4096)
  let slotted=padding+meta+entry+desc(0,entry.count,0)
  check(try read(slotted+footer(slotted.count+72)).consensusMode == "Standard","indexed slot without descriptor")
  let hugeBody=Data(repeating:0,count:4096)+desc(3,4096,0)+text(22,"I_Log")+desc(1,text(22,"I_Log").count)
  check(try read(hugeBody+footer(hugeBody.count+72)).bytesRead < 150,"telemetry skipped")
  let good=sequential([text(22,"I_Log")])
  try good.write(to:url)
  var calls=0
  do { _=try Insta360ColorMetadata.read(url,shouldCancel:{calls += 1;return calls>4});preconditionFailure("cancellation") } catch is CancellationError { count += 1 }
  do { _=try Insta360ColorMetadata.read(url.deletingLastPathComponent());preconditionFailure("directory") } catch { count += 1 }
  let fifoURL=url.appendingPathExtension("fifo")
  let fifoResult=fifoURL.withUnsafeFileSystemRepresentation { path in path.map { mkfifo($0, mode_t(0o600)) } ?? -1 }
  check(fifoResult == 0,"create FIFO fixture")
  do { _=try Insta360ColorMetadata.read(fifoURL);preconditionFailure("FIFO accepted or blocked") } catch { count += 1 }
  try? FileManager.default.removeItem(at:fifoURL)
  let f=try FileHandle(forWritingTo:url);try f.truncate(atOffset:8*1024*1024*1024);try f.seek(toOffset:8*1024*1024*1024);try f.write(contentsOf:good);try f.close()
  let start=Date(),r=try Insta360ColorMetadata.read(url)
  check(r.consensusMode == "I-Log" && r.bytesRead == good.count+6,"sparse reads")
  print("PASS Insta360: \(count) synthetic checks; sparse bytes=\(r.bytesRead), ms=\(Date().timeIntervalSince(start)*1000)")
  for path in CommandLine.arguments.dropFirst() {
   let u=URL(fileURLWithPath:path),start=Date(),r=try Insta360ColorMetadata.read(u)
   print("\(u.lastPathComponent): complete=\(r.complete) bytes=\(r.bytesRead) ms=\(Date().timeIntervalSince(start)*1000) mode=\(r.consensusMode ?? "unknown") failure=\(r.failure ?? "none")")
  }
 }
}
