import XCTest
@testable import MPCore

final class FFTTests: XCTestCase {
    func testRoundTrip() {
        let x = (0..<1024).map { sin(Double($0) * 0.1) + 0.3 * cos(Double($0) * 0.37) }
        let f = FFT.forward(real: x)
        let y = FFT.inverse(real: f.real, imag: f.imag)
        for i in 0..<x.count { XCTAssertEqual(x[i], y.real[i], accuracy: 1e-9) }
    }
    func testMatchesNaiveDFTIncludingSmallSizes() {
        for n in [1, 2, 4, 8, 16, 64] {
            let x = (0..<n).map { cos(Double($0) * 0.7) + 0.2 * Double($0) }
            let y = (0..<n).map { sin(Double($0) * 1.1) }
            let f = FFT.forward(real: x, imag: y)
            for k in 0..<n {
                var re = 0.0, im = 0.0
                for t in 0..<n {
                    let a = -2 * Double.pi * Double(k * t) / Double(n)
                    re += x[t] * cos(a) - y[t] * sin(a)
                    im += x[t] * sin(a) + y[t] * cos(a)
                }
                XCTAssertEqual(f.real[k], re, accuracy: 1e-9, "n=\(n) k=\(k)")
                XCTAssertEqual(f.imag[k], im, accuracy: 1e-9, "n=\(n) k=\(k)")
            }
        }
    }
    func testNextPowerOfTwo() {
        XCTAssertEqual(FFT.nextPowerOfTwo(0), 1)
        XCTAssertEqual(FFT.nextPowerOfTwo(1), 1)
        XCTAssertEqual(FFT.nextPowerOfTwo(5), 8)
        XCTAssertEqual(FFT.nextPowerOfTwo(1024), 1024)
    }
    func testImpulseIsFlat() {
        var x = [Double](repeating: 0, count: 256); x[0] = 1
        let f = FFT.forward(real: x)
        for i in 0..<256 { XCTAssertEqual(f.real[i], 1, accuracy: 1e-12); XCTAssertEqual(f.imag[i], 0, accuracy: 1e-12) }
    }
}
