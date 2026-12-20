import Foundation
import Metal
import MetalPerformanceShaders
import MetalPerformanceShadersGraph

/// GPU backend for `IroNightDenoiseCore`: a 12-layer FFDNet-style CNN (0.85 M parameters) on MPSGraph, fine-tuned on
/// simulated Bayer burst noise (see `scripts/night_denoise/`). Architecture and starting weights: cszn/KAIR, MIT.
final class IroNightNeuralDenoiser {
    static let shared = IroNightNeuralDenoiser()

    private struct Network {
        let graph: MPSGraph
        let input: MPSGraphTensor
        let output: MPSGraphTensor
    }

    private static let width = 96
    private static let layers = 12

    private let lock = NSLock()
    private var didPrepare = false
    private var isUsable = false
    private var weights: Data?
    private var network: Network?

    private init() {}

    /// Denoises the merged accumulator into `dst`. Returns false if the caller should fall back to the classic denoiser.
    func denoise(
        _ source: IroNightDenoiseCore.Source,
        into dst: IroNightDenoiseCore.Destination,
        amount: Float
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard prepare(), let net = network, let noise = IroNightDenoiseCore.estimateNoise(source) else { return false }
        return IroNightDenoiseCore.denoise(source, into: dst, model: noise, amount: amount) { input, half in
            self.run(net, input: input, edge: half)
        }
    }

    /// Loads the weights once and proves the GPU graph reproduces the reference output before any photo depends on it.
    private func prepare() -> Bool {
        if didPrepare { return isUsable }
        didPrepare = true

        let w = Self.width, inC = IroNightDenoiseCore.inputChannels, outC = IroNightDenoiseCore.outputChannels
        let expected = (inC * w * 9 + w) + (Self.layers - 2) * (w * w * 9 + w) + (w * outC * 9 + outC)
        guard let blob = Self.resource("iro_night_denoise_f16"), blob.count == expected * 2,
              let check = Self.resource("iro_night_denoise_check") else {
            NSLog("Iro night denoise: weights missing or wrong size")
            return false
        }
        weights = blob

        // 16x16 reference vector: input (13 planes) followed by the expected output (12 planes), float32
        let edge = 16, area = edge * edge
        let values = check.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        guard values.count == (inC + outC) * area, let probe = makeNetwork(edge: edge),
              let got = run(probe, input: Array(values[0..<(inC * area)]), edge: edge) else {
            NSLog("Iro night denoise: self-check could not run")
            return false
        }
        var worst: Float = 0
        for i in 0..<(outC * area) {
            let d = abs(got[i] - values[inC * area + i])
            worst = d.isFinite ? max(worst, d) : .infinity
        }
        guard worst < 0.02 else {
            NSLog("Iro night denoise: self-check failed, max error %f", worst)
            return false
        }
        network = makeNetwork(edge: IroNightDenoiseCore.tileSize / 2)
        isUsable = network != nil
        return isUsable
    }

    private static func resource(_ name: String) -> Data? {
        Bundle.module.url(forResource: name, withExtension: "bin", subdirectory: "leica_engine")
            .flatMap { try? Data(contentsOf: $0) }
    }

    private func makeNetwork(edge: Int) -> Network? {
        guard let blob = weights,
              let conv = MPSGraphConvolution2DOpDescriptor(
                strideInX: 1, strideInY: 1,
                dilationRateInX: 1, dilationRateInY: 1,
                groups: 1,
                paddingLeft: 1, paddingRight: 1, paddingTop: 1, paddingBottom: 1,
                paddingStyle: .explicit,
                dataLayout: .NCHW,
                weightsLayout: .OIHW
              ) else { return nil }
        let graph = MPSGraph()
        var cursor = 0
        func constant(_ shape: [Int]) -> MPSGraphTensor {
            let bytes = shape.reduce(1, *) * 2
            defer { cursor += bytes }
            return graph.constant(
                blob.subdata(in: cursor..<(cursor + bytes)),
                shape: shape.map { NSNumber(value: $0) },
                dataType: .float16
            )
        }

        let n = NSNumber(value: edge)
        let inC = IroNightDenoiseCore.inputChannels, outC = IroNightDenoiseCore.outputChannels
        let input = graph.placeholder(shape: [1, NSNumber(value: inC), n, n], dataType: .float32, name: "input")
        var x = graph.cast(input, to: .float16, name: "to_half")
        for layer in 0..<Self.layers {
            let cIn = layer == 0 ? inC : Self.width
            let cOut = layer == Self.layers - 1 ? outC : Self.width
            let w = constant([cOut, cIn, 3, 3])
            let b = constant([1, cOut, 1, 1])
            x = graph.addition(graph.convolution2D(x, weights: w, descriptor: conv, name: nil), b, name: nil)
            if layer < Self.layers - 1 { x = graph.reLU(with: x, name: nil) }
        }
        return Network(graph: graph, input: input, output: graph.cast(x, to: .float32, name: "to_float"))
    }

    private func run(_ net: Network, input: [Float], edge: Int) -> [Float]? {
        autoreleasepool {
            guard let device = LeicaApkEngine.shared.device, let queue = LeicaApkEngine.shared.commandQueue else { return nil }
            let n = NSNumber(value: edge)
            let feed = MPSGraphTensorData(
                device: MPSGraphDevice(mtlDevice: device),
                data: input.withUnsafeBufferPointer { Data(buffer: $0) },
                shape: [1, NSNumber(value: IroNightDenoiseCore.inputChannels), n, n],
                dataType: .float32
            )
            let results = net.graph.run(
                with: queue,
                feeds: [net.input: feed],
                targetTensors: [net.output],
                targetOperations: nil
            )
            guard let tensor = results[net.output] else { return nil }
            // NaN-filled so an unwritten buffer is caught by the caller's sanity check
            var out = [Float](repeating: .nan, count: IroNightDenoiseCore.outputChannels * edge * edge)
            tensor.mpsndarray().readBytes(&out, strideBytes: nil)
            return out
        }
    }
}
