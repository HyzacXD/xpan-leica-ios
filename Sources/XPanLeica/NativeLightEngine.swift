import CoreImage
import Metal

/// Runs Authentic Lighting on the GPU. Viewfinder and saved photo take exactly the same path, so they look the same.
final class NativeLightEngine: @unchecked Sendable {
    static let shared = NativeLightEngine()

    private let pso: MTLComputePipelineState?

    private init() {
        pso = LeicaApkEngine.shared.device.flatMap { dev in
            guard let lib = try? dev.makeLibrary(source: NativeLightShader.source, options: nil),
                  let fn = lib.makeFunction(name: "native_light") else { return nil }
            return try? dev.makeComputePipelineState(function: fn)
        }
    }

    func apply(to input: CIImage) -> CIImage {
        let gpu = LeicaApkEngine.shared
        let ext = input.extent
        let w = Int(ext.width.rounded()), h = Int(ext.height.rounded())
        guard w > 16, h > 16, let pso, let queue = gpu.commandQueue, let field = analyze(input) else { return input }

        // Half floats keep skies free of banding when a filter follows; 48 MP photos stay at 8 bit to fit in memory
        let format: MTLPixelFormat = w * h > 20_000_000 ? .bgra8Unorm : .rgba16Float
        guard let inTex = gpu.renderCIImageToTexture(input, width: w, height: h, format: format),
              let outTex = gpu.makeTexture(width: w, height: h, format: format, usage: [.shaderWrite, .shaderRead]),
              let coefficients = queue.device.makeBuffer(bytes: field.coefficients, length: field.coefficients.count * MemoryLayout<SIMD2<Float>>.stride, options: .storageModeShared),
              let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else { return input }
        var u = field.uniforms
        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&u, length: MemoryLayout<NativeLightUniforms>.stride, index: 0)
        enc.setBuffer(coefficients, offset: 0, index: 1)
        gpu.dispatch2D(enc: enc, pso: pso, width: w, height: h)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        guard cmdBuf.status == .completed else { return input }
        return gpu.textureToCIImage(outTex, origin: ext.origin) ?? input
    }

    private func analyze(_ input: CIImage) -> NativeLightField? {
        let e = input.extent
        let g = NativeLightField.gridSize(width: e.width, height: e.height)
        let sx = CGFloat(g.width) / e.width, sy = CGFloat(g.height) / e.height
        // A filtered downscale: plain sampling would make a 12 MP photo and the viewfinder measure different light
        let small = input
            .transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
            .clampedToExtent()
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: sy, kCIInputAspectRatioKey: sx / sy])
            .cropped(to: CGRect(x: 0, y: 0, width: g.width, height: g.height))
        var rgba = [UInt8](repeating: 0, count: g.width * g.height * 4)
        LeicaApkEngine.shared.renderSmallToBitmap(small, buffer: &rgba, width: g.width, height: g.height)
        return NativeLightField(rgba: rgba, width: g.width, height: g.height)
    }
}
