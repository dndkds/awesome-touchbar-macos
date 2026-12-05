import Foundation
import Metal

let source = """
#include <metal_stdlib>
using namespace metal;
kernel void work(device uint *output [[buffer(0)]], uint id [[thread_position_in_grid]]) {
    uint value = id + 0x1234567u;
    for (uint i = 0; i < 128; ++i) {
        value ^= value >> 12;
        value ^= value << 25;
        value ^= value >> 27;
        value *= 0x2545F491u;
    }
    output[id] = value;
}
"""

let devices = MTLCopyAllDevices()
guard let device = MTLCreateSystemDefaultDevice() ?? devices.first,
      let queue = device.makeCommandQueue() else {
    fputs("Metal device unavailable (enumerated: \(devices.map(\.name)))\n", stderr); exit(1)
}
let library = try device.makeLibrary(source: source, options: nil)
guard let function = library.makeFunction(name: "work") else { exit(1) }
let pipeline = try device.makeComputePipelineState(function: function)
let count = 262_144
guard let buffer = device.makeBuffer(length: count * MemoryLayout<UInt32>.stride, options: .storageModeShared) else { exit(1) }
let start = ProcessInfo.processInfo.systemUptime
var last = 0
var total: UInt64 = 0
while true {
    guard let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else { exit(1) }
    encoder.setComputePipelineState(pipeline)
    encoder.setBuffer(buffer, offset: 0, index: 0)
    encoder.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1))
    encoder.endEncoding()
    command.commit()
    command.waitUntilCompleted()
    guard command.status == .completed else { fputs("Metal command failed\n", stderr); exit(1) }
    total += UInt64(count)
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    if Int(elapsed) > last {
        last = Int(elapsed)
        print("\(last),\(elapsed),\(total),0")
        fflush(stdout)
    }
}
