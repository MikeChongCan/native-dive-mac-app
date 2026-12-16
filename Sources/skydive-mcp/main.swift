import Foundation
import SkydiveCore

do {
  let fd = try Socket.open(server: false)
  defer { close(fd) }
  let socket = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
  let reader = Task.detached {
    do {
      while let bytes = try socket.read(upToCount: 65536), !bytes.isEmpty {
        try FileHandle.standardOutput.write(contentsOf: bytes)
      }
    } catch { exit(1) }
    exit(0)
  }
  while let line = readLine() { try socket.write(contentsOf: Data((line + "\n").utf8)) }
  shutdown(fd, SHUT_WR)
  await reader.value
} catch {
  FileHandle.standardError.write(Data("Open Skydive Mac and enable MCP in Settings.\n".utf8))
  exit(1)
}
