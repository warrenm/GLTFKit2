import simd

func lerp(_ a: Float, _ b: Float, _ t: Float) -> Float {
    return a + t * (b - a)
}

func lerp(_ a: simd_float3, _ b: simd_float3, _ t: Float) -> simd_float3 {
    return a + t * (b - a)
}

func lerp(_ a: simd_quatf, _ b: simd_quatf, _ t: Float) -> simd_quatf {
    return simd_quatf(vector: a.vector + t * (b.vector - a.vector))
}

func unlerp(_ a: Float, _ b: Float, _ t: Float) -> Float {
    if a == b { return 0 } // No solution; avoid division by zero
    return (t - a) / (b - a)
}

private func cubicInterpolation<T: SIMD>(_ values: [T], key: Int, t: Float, duration: Float) -> T where T.Scalar == Float {
    let c = GLTFCubicSplineCoefficients(t, duration)
    let i = key * 3 + 1
    let left = values[i] * c.x + values[i + 1] * c.y
    let right = values[i + 2] * c.z + values[i + 3] * c.w
    return left + right
}

protocol GLTFAnimatedValue {
    var sampleCount: Int { get }
    var minimumTime: Float { get }
    var maximumTime: Float { get }
    var interpolation: GLTFInterpolationMode { get }
    var keyTimes: [Float] { get }
}

extension GLTFAnimatedValue {
    var sampleCount: Int {
        return keyTimes.count
    }

    var minimumTime: Float {
        return keyTimes.first ?? 0.0
    }

    var maximumTime: Float {
        return keyTimes.last ?? 0.0
    }

    func keyTimeIndicesForTime(_ time: Float) -> (index: Int, nextIndex: Int)? {
        guard !keyTimes.isEmpty else { return nil }
        if time <= keyTimes[0] {
            return (0, 0)
        }
        if time >= keyTimes[keyTimes.count - 1] {
            let lastIndex = keyTimes.count - 1
            return (lastIndex, lastIndex)
        }
        // Binary search
        var low = 0
        var high = keyTimes.count - 1
        while low < high - 1 {
            let mid = (low + high) / 2
            if keyTimes[mid] <= time {
                low = mid
            } else {
                high = mid
            }
        }
        return (low, high)
    }
}

class GLTFAnimatedVector3 : GLTFAnimatedValue {
    let keyTimes: [Float]
    let values: [SIMD3<Float>]
    let interpolation: GLTFInterpolationMode

    init(keyTimes: [Float], values: [SIMD3<Float>], interpolation: GLTFInterpolationMode) {
        precondition(((interpolation == .cubic) && (values.count == keyTimes.count * 3)) ||
                     (values.count == keyTimes.count))

        self.keyTimes = keyTimes
        self.values = values
        self.interpolation = interpolation
    }

    func value(at time: Float) -> SIMD3<Float> {
        guard !values.isEmpty else { return [0, 0, 0] }

        guard let (index, nextIndex) = keyTimeIndicesForTime(time) else {
            return values[0]
        }

        if index == nextIndex {
            return values[interpolation == .cubic ? index * 3 + 1 : index]
        }

        let t0 = keyTimes[index]
        let t1 = keyTimes[nextIndex]
        let factor = unlerp(t0, t1, time)

        switch interpolation {
        case .step:
            return values[index]
        case .linear:
            return lerp(values[index], values[nextIndex], factor)
        case .cubic:
            return cubicInterpolation(values, key: index, t: factor, duration: t1 - t0)
        default:
            return lerp(values[index], values[nextIndex], factor)
        }
    }
}

class GLTFAnimatedQuaternion : GLTFAnimatedValue {
    let keyTimes: [Float]
    let values: [SIMD4<Float>]
    let interpolation: GLTFInterpolationMode

    init(keyTimes: [Float], values: [simd_quatf], interpolation: GLTFInterpolationMode) {
        self.keyTimes = keyTimes
        self.values = values.map { $0.vector }
        self.interpolation = interpolation
    }

    func value(at time: Float) -> simd_quatf {
        guard !values.isEmpty else { return simd_quatf() }

        guard let (index, nextIndex) = keyTimeIndicesForTime(time) else {
            return simd_quatf(vector: values[0])
        }

        if index == nextIndex {
            return simd_quatf(vector: values[interpolation == .cubic ? index * 3 + 1 : index])
        }

        let t0 = keyTimes[index]
        let t1 = keyTimes[nextIndex]
        let factor = unlerp(t0, t1, time)

        switch interpolation {
        case .step:
            return simd_quatf(vector: values[index])
        case .cubic:
            let vector = cubicInterpolation(values, key: index, t: factor, duration: t1 - t0)
            return simd_quatf(vector: simd_normalize(vector))
        default:
            return simd_slerp(simd_quatf(vector: values[index]), simd_quatf(vector: values[nextIndex]), factor)
        }
    }
}

class GLTFTransformSampler {
    let startTime: Float
    let endTime: Float
    let recommendedSampleInterval: Float
    let translation: GLTFAnimatedVector3
    let rotation: GLTFAnimatedQuaternion
    let scale: GLTFAnimatedVector3
    let hasStepChannel: Bool

    init(target: GLTFNode, translationChannel: GLTFAnimationChannel?,
         rotationChannel: GLTFAnimationChannel?, scaleChannel: GLTFAnimationChannel?,
         maximumSampleInterval: Float)
    {
        var minTime: Float = .infinity, maxTime: Float = -.infinity
        for channel in [translationChannel, rotationChannel, scaleChannel] {
            if let sampler = channel?.sampler {
                let input = sampler.input
                let channelMinTime = input.minValues.first?.floatValue ?? .infinity
                let channelMaxTime = input.maxValues.first?.floatValue ?? -.infinity
                minTime = min(minTime, channelMinTime)
                maxTime = max(maxTime, channelMaxTime)
            }
        }
        var translationTimes = [minTime]; var translationValues = [target.translation]
        var translationInterp = GLTFInterpolationMode.linear
        if let sampler = translationChannel?.sampler,
           let times = packedFloatArray(for: sampler.input),
           let values = packedFloat3Array(for: sampler.output)
        {
            translationTimes = times
            translationValues = values
            translationInterp = sampler.interpolationMode

        }
        var rotationTimes = [minTime]; var rotationValues = [target.rotation]
        var rotationInterp = GLTFInterpolationMode.linear
        if let sampler = rotationChannel?.sampler,
           let times = packedFloatArray(for: sampler.input),
           let values = packedQuatfArray(for: sampler.output)
        {
            rotationTimes = times
            rotationValues = values
            rotationInterp = sampler.interpolationMode
        }
        var scaleTimes = [minTime]; var scaleValues = [target.scale]
        var scaleInterp = GLTFInterpolationMode.linear
        if let sampler = scaleChannel?.sampler,
           let times = packedFloatArray(for: sampler.input),
           let values = packedFloat3Array(for: sampler.output)
        {
            scaleTimes = times
            scaleValues = values
            scaleInterp = sampler.interpolationMode
        }
        startTime = minTime
        endTime = maxTime
        hasStepChannel = (translationInterp == .step) || (rotationInterp == .step) || (scaleInterp == .step)

        translation = GLTFAnimatedVector3(keyTimes: translationTimes, values: translationValues, interpolation: translationInterp)
        rotation = GLTFAnimatedQuaternion(keyTimes: rotationTimes, values: rotationValues, interpolation: rotationInterp)
        scale = GLTFAnimatedVector3(keyTimes: scaleTimes, values: scaleValues, interpolation: scaleInterp)

        let duration = maxTime - minTime
        let averageKeyDuration = duration / Float(max(translationTimes.count, max(rotationTimes.count, scaleTimes.count)))
        recommendedSampleInterval = duration > 0 ? min(averageKeyDuration, maximumSampleInterval) : maximumSampleInterval
    }
}
