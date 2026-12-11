import COpenXR
import MetalPerformanceShaders
import simd

// Per playback. Updates and draws use one ordered Metal command queue.
final class VideoFilter {
    private enum Layout: Equatable {
        case panel(Int)
        case stereo(vertical: Bool, reversed: Bool)
    }

    private weak var source: VideoFrame?
    private var layout: Layout?
    private var planes: [(MTLTexture, MTLTexture)] = []
    private var scaler: MPSImageLanczosScale?

    func textures(for frame: VideoFrame, eye: Int) -> (MTLTexture, MTLTexture) {
        planes.isEmpty ? (frame.luma, frame.chroma) : planes[min(eye, planes.count - 1)]
    }

    func preparePanel(_ frame: VideoFrame, uv: VideoUV, model: simd_float4x4,
                      views: [XrView], sizes: [Vec2], command: MTLCommandBuffer) throws {
        let sourceSize = Vec2(Float(frame.luma.width), Float(frame.luma.height))
        let width = simd_length(Vec2(uv.u.x, uv.v.x) * sourceSize)
        let height = simd_length(Vec2(uv.u.y, uv.v.y) * sourceSize)
        var ratio = Float.infinity
        for (view, size) in zip(views, sizes) {
            let mvp = view.fov.projection * simd_inverse(view.pose.matrix) * model
            // Bound the magnification on the near side of a tilted panel.
            let corners = [Vec2(-0.5, -0.5), Vec2(0.5, -0.5), Vec2(-0.5, 0.5), Vec2(0.5, 0.5)]
            let clip = corners.map { mvp * Vec4($0.x, $0.y, 0, 1) }
            guard let near = clip.map(\.w).min(), near > 0.04 else { ratio = 1; break }
            for point in clip {
                let ndc = Vec2(point.x, point.y) / point.w
                func pixelSpan(_ axis: Vec4) -> Float {
                    simd_length((Vec2(axis.x, axis.y) - ndc * axis.w) * size) / (2 * near)
                }
                ratio = min(ratio, width / pixelSpan(mvp.columns.0), height / pixelSpan(mvp.columns.1))
            }
        }
        let lod = ratio.isFinite ? log2(max(1, ratio)) : 0
        var level = min(14, Int(lod))
        if case .panel(let previous) = layout, lod >= Float(previous) - 0.15, lod < Float(previous + 1) + 0.15 {
            level = previous
        }
        try prepare(frame, layout: .panel(level), command: command)
    }

    func preparePanorama(_ frame: VideoFrame, uv: VideoUV, command: MTLCommandBuffer) throws {
        let vertical = abs(uv.v.x) > abs(uv.u.x)
        try prepare(frame, layout: .stereo(vertical: vertical, reversed: (vertical ? uv.v.x : uv.u.x) < 0),
                    command: command)
    }

    private func prepare(_ frame: VideoFrame, layout desired: Layout, command: MTLCommandBuffer) throws {
        if layout == desired, source === frame { return }
        let reuse = layout == desired
        func target(_ input: MTLTexture, width: Int, height: Int, mips: Bool, old: MTLTexture?) throws -> MTLTexture {
            if reuse, let old, old !== input, old.width == width, old.height == height,
               old.storageMode == .private { return old }
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: input.pixelFormat,
                        width: width, height: height, mipmapped: mips)
            desc.storageMode = .private
            desc.usage = mips ? .shaderRead : [.shaderRead, .shaderWrite]
            guard let result = input.device.makeTexture(descriptor: desc) else {
                throw MiruError("Could not allocate a video filter texture")
            }
            return result
        }
        var result: [(MTLTexture, MTLTexture)] = []
        switch desired {
        case .panel(let level) where level > 0:
            let scaler = self.scaler ?? MPSImageLanczosScale(device: frame.luma.device)
            scaler.edgeMode = .clamp
            self.scaler = scaler
            func reduce(_ input: MTLTexture, level: Int, old: MTLTexture?) throws -> MTLTexture {
                guard level > 0 else { return input }
                let output = try target(input, width: max(1, input.width >> level),
                                        height: max(1, input.height >> level), mips: false, old: old)
                scaler.encode(commandBuffer: command, sourceTexture: input, destinationTexture: output)
                return output
            }
            result = [(try reduce(frame.luma, level: level, old: planes.first?.0),
                       try reduce(frame.chroma, level: level - 1, old: planes.first?.1))]
        case .panel: break
        case .stereo(let vertical, let reversed):
            guard let blit = command.makeBlitCommandEncoder() else { throw MiruError("Could not filter panorama") }
            defer { blit.endEncoding() }
            for eye in 0..<2 {
                func split(_ input: MTLTexture, old: MTLTexture?) throws -> MTLTexture {
                    let width = vertical ? input.width : max(1, input.width / 2)
                    let height = vertical ? max(1, input.height / 2) : input.height
                    let output = try target(input, width: width, height: height, mips: true, old: old)
                    let high = (eye == 1) != reversed
                    let origin = MTLOrigin(x: high ? input.width - width : 0,
                                           y: high ? input.height - height : 0, z: 0)
                    blit.copy(from: input, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin,
                              sourceSize: MTLSize(width: width, height: height, depth: 1),
                              to: output, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
                    if output.mipmapLevelCount > 1 { blit.generateMipmaps(for: output) }
                    return output
                }
                let old = planes.indices.contains(eye) ? planes[eye] : nil
                result.append((try split(frame.luma, old: old?.0), try split(frame.chroma, old: old?.1)))
            }
        }
        planes = result
        layout = desired
        source = frame
    }
}
