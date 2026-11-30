#include "audiotap.hpp"

#import <Accelerate/Accelerate.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/AudioHardware.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstring>
#include <deque>
#include <vector>

#include <dispatch/dispatch.h>

#include <qcoreapplication.h>
#include <qlogging.h>
#include <qmetaobject.h>
#include <qpointer.h>

namespace qs::cocoa {

namespace {

constexpr int kSampleRate = 44100;
constexpr int kHop = 368; // ~120 frames/sec at 44.1 kHz
constexpr int kBands24 = 24;
constexpr int kBands50 = 50;
constexpr double kBandLo = 40.0;
constexpr double kBandHi = 14000.0;
constexpr double kLeadLo = 150.0;
constexpr double kLeadHi = 1100.0;
constexpr double kBassLo = 44.0;
constexpr double kBassHi = 200.0;
constexpr double kLeadClarity = 0.82;

constexpr int kRingCapacity = 1 << 16; // 65536 samples (~1.48 s at 44.1 kHz), power of 2

float clampf(float x, float lo, float hi) {
	return x < lo ? lo : (x > hi ? hi : x);
}

double clampd(double x, double lo, double hi) {
	return x < lo ? lo : (x > hi ? hi : x);
}

// Single-producer (CoreAudio IOProc thread), single-consumer (DSP serial queue) ring buffer.
struct SpscRing {
	std::array<float, kRingCapacity> buf {};
	std::atomic<size_t> writePos {0};
	std::atomic<size_t> readPos {0};

	void reset() {
		this->readPos.store(0, std::memory_order_relaxed);
		this->writePos.store(0, std::memory_order_relaxed);
	}

	void push(const float* samples, size_t count) {
		const size_t w = this->writePos.load(std::memory_order_relaxed);
		const size_t r = this->readPos.load(std::memory_order_acquire);
		const size_t avail = kRingCapacity - (w - r);
		const size_t n = std::min(count, avail);
		for (size_t i = 0; i < n; ++i) {
			this->buf[(w + i) & (kRingCapacity - 1)] = samples[i];
		}
		this->writePos.store(w + n, std::memory_order_release);
	}

	size_t available() const {
		const size_t w = this->writePos.load(std::memory_order_acquire);
		const size_t r = this->readPos.load(std::memory_order_relaxed);
		return w - r;
	}

	bool pop(float* out, size_t count) {
		const size_t w = this->writePos.load(std::memory_order_acquire);
		const size_t r = this->readPos.load(std::memory_order_relaxed);
		if (w - r < count) return false;
		for (size_t i = 0; i < count; ++i) {
			out[i] = this->buf[(r + i) & (kRingCapacity - 1)];
		}
		this->readPos.store(r + count, std::memory_order_release);
		return true;
	}
};

struct RoleTracker {
	std::deque<double> hist;
	double floorVal;
	double k;
	double refractory;
	double prev = 0.0;
	double peak = 0.0;
	double last = -1e9;

	RoleTracker(double floorVal_, double k_, double refractory_)
	    : floorVal(floorVal_), k(k_), refractory(refractory_) {}

	void reset() {
		this->hist.clear();
		this->prev = 0.0;
		this->peak = 0.0;
		this->last = -1e9;
	}

	double update(double flux, double t) {
		double thr = 1e9;
		if (this->hist.size() >= 10) {
			double sum = 0.0;
			for (double v: this->hist) sum += v;
			const double mean = sum / static_cast<double>(this->hist.size());
			double var = 0.0;
			for (double v: this->hist) {
				const double d = v - mean;
				var += d * d;
			}
			const double stdev = std::sqrt(var / static_cast<double>(this->hist.size()));
			thr = mean + this->k * stdev + this->floorVal;
		}
		this->peak = std::max(this->peak * 0.997, flux);
		const bool fire = (flux > thr && flux >= this->prev * 0.98 && (t - this->last) >= this->refractory);
		this->prev = flux;
		if (this->hist.size() >= 120) this->hist.pop_front();
		this->hist.push_back(flux);
		if (!fire) return 0.0;
		this->last = t;
		return clampd(flux / std::max(this->peak, 1e-9), 0.05, 1.0);
	}
};

// Precomputed vDSP FFT + DSP state mirroring scripts/cava/sekai_analyzer.py
// plus a 50-band spectrum for PcCavaService / shader styles.
struct DspEngine {
	FFTSetup fft4096 = nullptr;
	FFTSetup fft2048 = nullptr;
	FFTSetup fft1024 = nullptr;

	std::array<float, 4096> hann4096 {};
	std::array<float, 1024> hann1024 {};
	std::array<float, 4096> buf {};

	// Reusable scratch buffers
	std::array<float, 4096> win4096 {};
	std::array<float, 2048> splitReal4096 {};
	std::array<float, 2048> splitImag4096 {};
	std::array<float, 2049> spec4096 {};

	std::array<float, 1024> win1024 {};
	std::array<float, 512> splitReal1024 {};
	std::array<float, 512> splitImag1024 {};
	std::array<float, 513> spec1024 {};
	std::array<float, 513> prevL {};

	std::array<float, 1024> splitReal2048 {};
	std::array<float, 1024> splitImag2048 {};

	// Band bin ranges and tilts
	std::array<std::vector<int>, kBands24> bandIdx24 {};
	std::array<float, kBands24> tiltDb24 {};
	std::array<std::vector<int>, kBands50> bandIdx50 {};
	std::array<float, kBands50> tiltDb50 {};
	std::array<double, kBands50> smooth50 {};

	float refDb = -40.0F;
	float peak = 0.05F;
	double fluxFollow = 0.05;
	double t = 0.0;
	int tick = 0;

	RoleTracker trKick {0.02, 1.0, 0.12};
	RoleTracker trSnare {0.05, 1.5, 0.12};
	RoleTracker trHat {0.04, 1.4, 0.06};
	double lastKick = -1.0;
	double lastSnare = -1.0;

	// Lead tracking
	bool hasLastV = false;
	double lastVPos = 0.0;
	double lastVClar = 0.0;
	std::deque<double> leadHist;
	double leadLastHz = 0.0;
	double leadLastT = -1.0;

	// Bass tracking
	double bassHz = 0.0;
	double bassCand = 0.0;
	int bassCandN = 0;
	int bassGone = 0;
	double bassT = -1.0;

	DspEngine() {
		this->fft4096 = vDSP_create_fftsetup(12, kFFTRadix2); // 2^12 = 4096
		this->fft2048 = vDSP_create_fftsetup(11, kFFTRadix2); // 2^11 = 2048
		this->fft1024 = vDSP_create_fftsetup(10, kFFTRadix2); // 2^10 = 1024

		// np.hanning(N) is periodic=False (symmetric): 0.5*(1 - cos(2*pi*n/(N-1)))
		for (int i = 0; i < 4096; ++i) {
			this->hann4096[i] = 0.5F * (1.0F - std::cos(2.0F * static_cast<float>(M_PI) * i / 4095.0F));
		}
		for (int i = 0; i < 1024; ++i) {
			this->hann1024[i] = 0.5F * (1.0F - std::cos(2.0F * static_cast<float>(M_PI) * i / 1023.0F));
		}

		auto initBands = [](auto& idxArr, auto& tiltArr, int nbands, double lo, double hi) {
			for (int i = 0; i < nbands; ++i) {
				const double e0 = lo * std::pow(hi / lo, static_cast<double>(i) / nbands);
				const double e1 = lo * std::pow(hi / lo, static_cast<double>(i + 1) / nbands);
				const double centre = std::sqrt(e0 * e1);
				tiltArr[i] = static_cast<float>(3.0 * std::log2(std::max(centre, 100.0) / 100.0));

				int bestBin = 0;
				double bestDist = 1e9;
				const double mid = 0.5 * (e0 + e1);
				for (int bin = 0; bin <= 2048; ++bin) {
					const double freq = static_cast<double>(bin) * kSampleRate / 4096.0;
					if (freq >= e0 && freq < e1) idxArr[i].push_back(bin);
					const double dist = std::abs(freq - mid);
					if (dist < bestDist) {
						bestDist = dist;
						bestBin = bin;
					}
				}
				if (idxArr[i].empty()) idxArr[i].push_back(bestBin);
			}
		};

		initBands(this->bandIdx24, this->tiltDb24, kBands24, kBandLo, kBandHi);
		initBands(this->bandIdx50, this->tiltDb50, kBands50, 50.0, kBandHi);
	}

	~DspEngine() {
		if (this->fft4096) vDSP_destroy_fftsetup(this->fft4096);
		if (this->fft2048) vDSP_destroy_fftsetup(this->fft2048);
		if (this->fft1024) vDSP_destroy_fftsetup(this->fft1024);
	}

	void reset() {
		this->buf.fill(0.0F);
		this->prevL.fill(0.0F);
		this->smooth50.fill(0.0);
		this->refDb = -40.0F;
		this->peak = 0.05F;
		this->fluxFollow = 0.05;
		this->t = 0.0;
		this->tick = 0;
		this->trKick.reset();
		this->trSnare.reset();
		this->trHat.reset();
		this->lastKick = -1.0;
		this->lastSnare = -1.0;
		this->hasLastV = false;
		this->leadHist.clear();
		this->leadLastHz = 0.0;
		this->leadLastT = -1.0;
		this->bassHz = 0.0;
		this->bassCand = 0.0;
		this->bassCandN = 0;
		this->bassGone = 0;
		this->bassT = -1.0;
	}

	// Real FFT magnitude spectrum of N-point signal (N = 4096 or 1024)
	void rfftMag4096(const float* input, float scaleDiv) {
		DSPSplitComplex split {this->splitReal4096.data(), this->splitImag4096.data()};
		vDSP_ctoz(reinterpret_cast<const DSPComplex*>(input), 2, &split, 1, 2048);
		vDSP_fft_zrip(this->fft4096, &split, 1, 12, FFT_FORWARD);
		// vDSP_fft_zrip scales by 2 relative to standard DFT
		const float inv = 0.5F / scaleDiv;
		this->spec4096[0] = std::abs(split.realp[0]) * inv;
		this->spec4096[2048] = std::abs(split.imagp[0]) * inv;
		for (int k = 1; k < 2048; ++k) {
			this->spec4096[k] = std::hypot(split.realp[k], split.imagp[k]) * inv;
		}
	}

	void rfftMag1024(const float* input, float scaleDiv) {
		DSPSplitComplex split {this->splitReal1024.data(), this->splitImag1024.data()};
		vDSP_ctoz(reinterpret_cast<const DSPComplex*>(input), 2, &split, 1, 512);
		vDSP_fft_zrip(this->fft1024, &split, 1, 10, FFT_FORWARD);
		const float inv = 0.5F / scaleDiv;
		this->spec1024[0] = std::abs(split.realp[0]) * inv;
		this->spec1024[512] = std::abs(split.imagp[0]) * inv;
		for (int k = 1; k < 512; ++k) {
			this->spec1024[k] = std::hypot(split.realp[k], split.imagp[k]) * inv;
		}
	}

	// Bandpass a 2048-sample frame to [lo, hi] Hz using 2048-point FFT, returning filtered signal,
	// band energy, and total energy.
	void bandSignal2048(const float* frame, double lo, double hi, std::array<float, 2048>& out, double& eBand, double& eAll) {
		DSPSplitComplex split {this->splitReal2048.data(), this->splitImag2048.data()};
		vDSP_ctoz(reinterpret_cast<const DSPComplex*>(frame), 2, &split, 1, 1024);
		vDSP_fft_zrip(this->fft2048, &split, 1, 11, FFT_FORWARD);

		// Compute Parseval energies on unscaled DFT (vDSP forward has factor 2, so /4 for |DFT|^2).
		double totalE = 0.0;
		double bandE = 0.0;

		const double dcE = 0.25 * static_cast<double>(split.realp[0]) * split.realp[0];
		const double nyqE = 0.25 * static_cast<double>(split.imagp[0]) * split.imagp[0];
		totalE += dcE + nyqE;
		if (0.0 < lo || 0.0 > hi) split.realp[0] = 0.0F;
		else bandE += dcE;
		const double nyqFreq = 0.5 * kSampleRate;
		if (nyqFreq < lo || nyqFreq > hi) split.imagp[0] = 0.0F;
		else bandE += nyqE;

		for (int k = 1; k < 1024; ++k) {
			const double freq = static_cast<double>(k) * kSampleRate / 2048.0;
			const double re = split.realp[k];
			const double im = split.imagp[k];
			const double binE = 0.25 * (re * re + im * im);
			totalE += binE;
			if (freq < lo || freq > hi) {
				split.realp[k] = 0.0F;
				split.imagp[k] = 0.0F;
			} else {
				bandE += binE;
			}
		}

		eBand = bandE;
		eAll = totalE;

		vDSP_fft_zrip(this->fft2048, &split, 1, 11, FFT_INVERSE);
		vDSP_ztoc(&split, 1, reinterpret_cast<DSPComplex*>(out.data()), 2, 1024);
		// vDSP forward + inverse scales by 2*N = 4096
		const float inv = 1.0F / 4096.0F;
		vDSP_vsmul(out.data(), 1, &inv, out.data(), 1, 2048);
	}

	// McLeod NSDF pitch method on a 2048-sample band-limited frame using 4096-point FFT autocorrelation.
	std::pair<double, double> nsdfPitch(const std::array<float, 2048>& y, double fmin, double fmax) {
		constexpr int n = 2048;
		const int lmin = static_cast<int>(kSampleRate / fmax);
		const int lmax = std::min(static_cast<int>(kSampleRate / fmin), n / 2);

		float e = 0.0F;
		vDSP_dotpr(y.data(), 1, y.data(), 1, &e, n);
		if (e < 1e-12F || lmax <= lmin + 2) return {0.0, 0.0};

		// Zero-pad y[0..2047] into win4096[0..4095]
		std::memcpy(this->win4096.data(), y.data(), n * sizeof(float));
		std::memset(this->win4096.data() + n, 0, n * sizeof(float));

		DSPSplitComplex split {this->splitReal4096.data(), this->splitImag4096.data()};
		vDSP_ctoz(reinterpret_cast<const DSPComplex*>(this->win4096.data()), 2, &split, 1, 2048);
		vDSP_fft_zrip(this->fft4096, &split, 1, 12, FFT_FORWARD);

		// Power spectrum: real = (re^2 + im^2), imag = 0
		split.realp[0] = split.realp[0] * split.realp[0];
		split.imagp[0] = split.imagp[0] * split.imagp[0];
		for (int k = 1; k < 2048; ++k) {
			const float re = split.realp[k];
			const float im = split.imagp[k];
			split.realp[k] = re * re + im * im;
			split.imagp[k] = 0.0F;
		}

		vDSP_fft_zrip(this->fft4096, &split, 1, 12, FFT_INVERSE);
		vDSP_ztoc(&split, 1, reinterpret_cast<DSPComplex*>(this->win4096.data()), 2, 2048);

		// vDSP forward*2 * inverse*2 / 2? Forward scales by 2 (power by 4), inverse by N (total 4*N = 16384?
		// Wait: vDSP_fft_zrip forward = 2*DFT, inverse = 2*N*IDFT => forward*forward*inverse = 4*N -> wait:
		// standard DFT * conj(DFT) = N * autocorr; vDSP forward = 2*DFT -> |.|^2 = 4*|DFT|^2;
		// vDSP_fft_zrip inverse = N * 2 * IDFT? Actually vDSP forward+inverse on identity multiplies by 2*N = 8192,
		// so squaring forward adds one extra factor of 2 -> total factor 8192 * 2 = 16384 for unnormalized sum!
		// Even simpler: at lag=0, win4096[0] MUST equal e = sum(y^2), so normalize directly against win4096[0]!
		const double r0 = static_cast<double>(this->win4096[0]);
		if (r0 <= 1e-12) return {0.0, 0.0};
		const double rScale = static_cast<double>(e) / r0;

		std::array<double, n + 1> sq {};
		sq[0] = 0.0;
		for (int i = 0; i < n; ++i) sq[i + 1] = sq[i] + static_cast<double>(y[i]) * y[i];

		std::vector<double> nsdf(static_cast<size_t>(lmax + 2), 0.0);
		for (int tau = 0; tau <= lmax + 1; ++tau) {
			const double r = static_cast<double>(this->win4096[tau]) * rScale;
			const double m = sq[n - tau] + (sq[n] - sq[tau]);
			nsdf[tau] = 2.0 * r / std::max(m, 1e-12);
		}

		int firstNeg = -1;
		for (int tau = 0; tau <= lmax; ++tau) {
			if (nsdf[tau] < 0.0) {
				firstNeg = tau;
				break;
			}
		}
		if (firstNeg < 0) return {0.0, 0.0};
		const int start = std::max(firstNeg, lmin);
		if (start >= lmax) return {0.0, 0.0};

		std::vector<int> peaks;
		double best = -1e9;
		for (int i = start; i < lmax; ++i) {
			if (nsdf[i] > nsdf[i - 1] && nsdf[i] >= nsdf[i + 1] && nsdf[i] > 0.0) {
				peaks.push_back(i);
				if (nsdf[i] > best) best = nsdf[i];
			}
		}
		if (peaks.empty()) return {0.0, 0.0};

		int bi = peaks[0];
		for (int p: peaks) {
			if (nsdf[p] >= 0.92 * best) {
				bi = p;
				break;
			}
		}

		const double a = nsdf[bi - 1];
		const double b = nsdf[bi];
		const double c = nsdf[std::min(bi + 1, lmax)];
		const double den = a - 2.0 * b + c;
		const double off = (den < -1e-12) ? (0.5 * (a - c) / den) : 0.0;
		const double lag = static_cast<double>(bi) + clampd(off, -0.5, 0.5);
		if (lag <= 0.0) return {0.0, 0.0};
		return {static_cast<double>(kSampleRate) / lag, clampd(b, 0.0, 1.0)};
	}

	struct FrameOut {
		std::array<double, kBands50> b50 {};
		std::array<double, kBands24> b24 {};
		QVariantMap analyzer {};
	};

	FrameOut processHop(const float* hop, bool want50, bool want24, bool wantAnalyzer) {
		std::memmove(this->buf.data(), this->buf.data() + kHop, (4096 - kHop) * sizeof(float));
		std::memcpy(this->buf.data() + (4096 - kHop), hop, kHop * sizeof(float));
		this->t += static_cast<double>(kHop) / kSampleRate;
		const double now = this->t;

		float amp = 0.0F;
		vDSP_maxmgv(hop, 1, &amp, kHop);

		FrameOut out;
		if (amp < 1e-4F) {
			this->fluxFollow *= 0.995;
			this->hasLastV = false;
			for (int i = 0; i < kBands50; ++i) {
				this->smooth50[i] *= 0.85;
				if (this->smooth50[i] < 0.5) this->smooth50[i] = 0.0;
				out.b50[i] = this->smooth50[i];
			}
			out.b24.fill(0.0);
			if (wantAnalyzer) {
				QVariantList bList;
				bList.reserve(kBands24);
				for (int i = 0; i < kBands24; ++i) bList.append(0);
				out.analyzer.insert(QStringLiteral("b"), bList);
				out.analyzer.insert(QStringLiteral("o"), 0.0);
				out.analyzer.insert(QStringLiteral("e"), QVariantList {});
			}
			return out;
		}

		this->peak = std::max({this->peak * 0.99925F, amp, 0.02F});

		// Compute 4096-point Hann FFT when any output is demanded
		if (want50 || want24 || wantAnalyzer) {
			vDSP_vmul(this->buf.data(), 1, this->hann4096.data(), 1, this->win4096.data(), 1, 4096);
			this->rfftMag4096(this->win4096.data(), 1024.0F);

			// 24-band meters (also needed by analyzer)
			if (want24 || wantAnalyzer) {
				std::array<float, kBands24> db {};
				float top = -1e9F;
				for (int i = 0; i < kBands24; ++i) {
					float m = 0.0F;
					for (int idx: this->bandIdx24[i]) {
						if (this->spec4096[idx] > m) m = this->spec4096[idx];
					}
					db[i] = 20.0F * std::log10(m + 1e-7F) + this->tiltDb24[i];
					if (db[i] > top) top = db[i];
				}
				this->refDb = std::max(top, this->refDb - 0.025F);
				for (int i = 0; i < kBands24; ++i) {
					const float rel = clampf((db[i] - (this->refDb - 48.0F)) / 48.0F, 0.0F, 1.0F);
					const double lv = std::pow(static_cast<double>(rel), 1.3);
					out.b24[i] = std::floor(lv * 1000.0);
				}
			}

			// 50-band meters for PcCavaService / shader styles
			if (want50) {
				std::array<float, kBands50> db {};
				float top = -1e9F;
				for (int i = 0; i < kBands50; ++i) {
					float m = 0.0F;
					for (int idx: this->bandIdx50[i]) {
						if (this->spec4096[idx] > m) m = this->spec4096[idx];
					}
					db[i] = 20.0F * std::log10(m + 1e-7F) + this->tiltDb50[i];
					if (db[i] > top) top = db[i];
				}
				if (!(want24 || wantAnalyzer)) {
					this->refDb = std::max(top, this->refDb - 0.025F);
				}
				for (int i = 0; i < kBands50; ++i) {
					const float rel = clampf((db[i] - (this->refDb - 48.0F)) / 48.0F, 0.0F, 1.0F);
					const double target = std::pow(static_cast<double>(rel), 1.25) * 1000.0;
					const double k = target > this->smooth50[i] ? 0.41 : 0.16;
					this->smooth50[i] += (target - this->smooth50[i]) * k;
					out.b50[i] = this->smooth50[i];
				}
			}
		}

		if (!wantAnalyzer) return out;

		// Normalized window x = buf / peak * 0.5
		std::array<float, 4096> x {};
		const float xScale = 0.5F / this->peak;
		vDSP_vsmul(this->buf.data(), 1, &xScale, x.data(), 1, 4096);

		// 1024-point Hann FFT spectral flux on x[3072..4095]
		vDSP_vmul(x.data() + 3072, 1, this->hann1024.data(), 1, this->win1024.data(), 1, 1024);
		this->rfftMag1024(this->win1024.data(), 256.0F);

		std::array<float, 513> L {};
		std::array<float, 513> rise {};
		for (int i = 0; i < 513; ++i) {
			L[i] = std::log1p(300.0F * this->spec1024[i]);
			const float left = (i > 0) ? this->prevL[i - 1] : 0.0F;
			const float mid = this->prevL[i];
			const float right = (i < 512) ? this->prevL[i + 1] : 0.0F;
			const float ref = std::max({left, mid, right});
			rise[i] = std::max(L[i] - ref, 0.0F);
		}
		this->prevL = L;

		auto bandMean = [&](int b0, int b1) -> double {
			double sum = 0.0;
			for (int i = b0; i < b1; ++i) sum += static_cast<double>(rise[i]);
			return sum / static_cast<double>(b1 - b0);
		};

		const double low = bandMean(1, 4);
		const double body = bandMean(4, 15);
		const double noise = bandMean(47, 210);
		const double hat = bandMean(163, 373);
		const double total = 1.25 * low + body + noise + 0.6 * hat;
		this->fluxFollow = std::max({this->fluxFollow * 0.9975, total, 0.02});

		QVariantList events;
		const double kHit = this->trKick.update(low, now);
		const double sHit = this->trSnare.update(std::min(body, noise * 1.2), now);
		const double hHit = this->trHat.update(hat, now);

		if (sHit > 0.0) {
			events.append(QVariant(QVariantList {QStringLiteral("s"), std::round(sHit * 100.0) / 100.0}));
			this->lastSnare = now;
		}
		if (kHit > 0.0) {
			events.append(QVariant(QVariantList {QStringLiteral("k"), std::round(kHit * 100.0) / 100.0}));
			this->lastKick = now;
		}
		if (hHit > 0.0 && (now - this->lastSnare) > 0.05 && (now - this->lastKick) > 0.04) {
			events.append(QVariant(QVariantList {QStringLiteral("h"), std::round(hHit * 100.0) / 100.0}));
		}

		// Lead tone + bass note every 4th hop (30 Hz)
		this->tick += 1;
		bool emitV = false;
		double vPos = 0.0;
		double vClar = 0.0;

		if (this->tick % 4 != 0) {
			if (this->hasLastV) {
				emitV = true;
				vPos = this->lastVPos;
				vClar = this->lastVClar;
			}
		} else {
			std::array<float, 2048> y {};
			double eLead = 0.0;
			double eAll = 0.0;
			this->bandSignal2048(x.data() + 2048, 130.0, 2500.0, y, eLead, eAll);
			const double ratio = eLead / std::max(eAll, 1e-12);
			auto [hz, clar] = this->nsdfPitch(y, kLeadLo, kLeadHi);
			const bool ok = (hz > 0.0 && clar >= kLeadClarity && ratio >= 0.12 && eAll > 1e-3);
			if (ok) {
				if (this->leadLastHz > 0.0 && (now - this->leadLastT) < 0.1) {
					for (double mult: {2.0, 0.5}) {
						if (std::abs(std::log2(hz * mult / this->leadLastHz)) < 0.1) {
							hz *= mult;
							break;
						}
					}
				}
				if (this->leadHist.size() >= 3) this->leadHist.pop_front();
				this->leadHist.push_back(hz);
				std::vector<double> sorted(this->leadHist.begin(), this->leadHist.end());
				std::sort(sorted.begin(), sorted.end());
				const double med = (sorted.size() % 2 != 0)
				                       ? sorted[sorted.size() / 2]
				                       : 0.5 * (sorted[sorted.size() / 2 - 1] + sorted[sorted.size() / 2]);
				this->leadLastHz = med;
				this->leadLastT = now;

				vPos = clampd(std::log2(med / kLeadLo) / std::log2(kLeadHi / kLeadLo), 0.0, 1.0);
				vPos = std::round(vPos * 1000.0) / 1000.0;
				vClar = std::round(clar * 100.0) / 100.0;
				emitV = true;
				this->hasLastV = true;
				this->lastVPos = vPos;
				this->lastVClar = vClar;
			} else {
				this->leadHist.clear();
				this->hasLastV = false;
			}

			// Bass note
			std::array<float, 2048> yb {};
			double eBass = 0.0;
			double eAllB = 0.0;
			this->bandSignal2048(x.data() + 2048, 35.0, 260.0, yb, eBass, eAllB);
			auto [bhz, bclar] = this->nsdfPitch(yb, kBassLo, kBassHi);
			const bool bOk = (bhz > 0.0 && bclar >= 0.85 && (eBass / std::max(eAllB, 1e-12)) >= 0.25);
			if (bOk) {
				this->bassGone = 0;
				if (this->bassCand > 0.0 && std::abs(12.0 * std::log2(bhz / this->bassCand)) < 0.7) {
					this->bassCandN += 1;
				} else {
					this->bassCand = bhz;
					this->bassCandN = 1;
				}
				if (this->bassCandN >= 2) {
					const bool moved =
					    (this->bassHz == 0.0 || std::abs(12.0 * std::log2(this->bassCand / this->bassHz)) >= 0.8);
					if (moved && (now - this->bassT) > 0.08) {
						double bPos = clampd(std::log2(this->bassCand / kBassLo) / std::log2(kBassHi / kBassLo), 0.0, 1.0);
						bPos = std::round(bPos * 1000.0) / 1000.0;
						const double bStr = std::round(clampd(eBass / std::max(eAllB, 1e-12), 0.2, 1.0) * 100.0) / 100.0;
						events.append(QVariant(QVariantList {QStringLiteral("b"), bStr, bPos}));
						this->bassHz = this->bassCand;
						this->bassT = now;
					}
				}
			} else {
				this->bassGone += 1;
				this->bassCandN = 0;
				if (this->bassGone > 18) this->bassHz = 0.0;
			}
		}

		QVariantList bList;
		bList.reserve(kBands24);
		for (int i = 0; i < kBands24; ++i) bList.append(static_cast<int>(out.b24[i]));

		out.analyzer.insert(QStringLiteral("b"), bList);
		// Scale per-hop onset strength by 0.5 so 120 Hz accumulation matches 60 Hz
		out.analyzer.insert(QStringLiteral("o"), std::round(clampd(total / this->fluxFollow, 0.0, 1.5) * 500.0) / 1000.0);
		out.analyzer.insert(QStringLiteral("e"), events);
		if (emitV) {
			out.analyzer.insert(QStringLiteral("v"), QVariantList {vPos, vClar});
		}
		return out;
	}
};

} // namespace

struct AudioTap::Impl {
	AudioTap* q = nullptr;
	std::atomic<int> demand50 {0};
	std::atomic<int> demand24 {0};
	std::atomic<int> demandAn {0};
	bool active = false;
	bool permissionDenied = false;

	QList<double> bands50;
	QList<double> bands24;

	// CoreAudio objects
	AudioObjectID tapID = kAudioObjectUnknown;
	AudioDeviceID aggDeviceID = kAudioObjectUnknown;
	AudioDeviceIOProcID ioProcID = nullptr;
	AudioStreamBasicDescription tapAsbd {};

	// RT -> DSP queue
	SpscRing ring;
	double resamplePhase = 0.0;
	float prevSample = 0.0F;
	bool hasPrevSample = false;
	std::vector<float> rtScratch;

	dispatch_queue_t dspQueue = nullptr;
	dispatch_source_t dspTimer = nullptr;
	DspEngine dsp;

	// Only emit when values change (avoids repainting silent frames)
	std::array<double, kBands50> last50 {};
	std::array<double, kBands24> last24 {};
	bool last50Zero = true;
	bool last24Zero = true;

	std::atomic<bool> shuttingDown {false};
	std::atomic<int> generation {0};

	bool wanted() const {
		return (this->demand50.load(std::memory_order_relaxed) > 0
		        || this->demand24.load(std::memory_order_relaxed) > 0
		        || this->demandAn.load(std::memory_order_relaxed) > 0);
	}

	static OSStatus ioProc(
	    AudioObjectID /*inDevice*/,
	    const AudioTimeStamp* /*inNow*/,
	    const AudioBufferList* inInputData,
	    const AudioTimeStamp* /*inInputTime*/,
	    AudioBufferList* /*outOutputData*/,
	    const AudioTimeStamp* /*inOutputTime*/,
	    void* inClientData
	) {
		auto* self = static_cast<Impl*>(inClientData);
		if (self == nullptr || inInputData == nullptr || self->shuttingDown.load(std::memory_order_relaxed)) {
			return noErr;
		}
		if (inInputData->mNumberBuffers == 0) return noErr;

		const auto& buf = inInputData->mBuffers[0];
		if (buf.mData == nullptr || buf.mDataByteSize == 0) return noErr;

		const bool isFloat = (self->tapAsbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0;
		const UInt32 bytesPerFrame = self->tapAsbd.mBytesPerFrame > 0 ? self->tapAsbd.mBytesPerFrame
		                                                             : (isFloat ? 4U : 2U);
		const UInt32 channels = std::max<UInt32>(1, buf.mNumberChannels);
		const UInt32 nFrames = buf.mDataByteSize / bytesPerFrame;
		if (nFrames == 0) return noErr;

		const double inRate = self->tapAsbd.mSampleRate > 0 ? self->tapAsbd.mSampleRate : kSampleRate;

		auto readMono = [&](UInt32 i) -> float {
			if (isFloat) {
				const auto* p = static_cast<const float*>(buf.mData);
				if (channels == 1) return p[i];
				float s = 0.0F;
				for (UInt32 c = 0; c < channels; ++c) s += p[i * channels + c];
				return s / static_cast<float>(channels);
			}
			const auto* p = static_cast<const int16_t*>(buf.mData);
			if (channels == 1) return static_cast<float>(p[i]) / 32768.0F;
			float s = 0.0F;
			for (UInt32 c = 0; c < channels; ++c) s += static_cast<float>(p[i * channels + c]) / 32768.0F;
			return s / static_cast<float>(channels);
		};

		if (std::abs(inRate - kSampleRate) < 1.0) {
			if (self->rtScratch.size() < nFrames) self->rtScratch.resize(nFrames);
			for (UInt32 i = 0; i < nFrames; ++i) self->rtScratch[i] = readMono(i);
			self->ring.push(self->rtScratch.data(), nFrames);
			return noErr;
		}

		// Resample inRate -> 44100 Hz via linear interpolation
		const double step = inRate / static_cast<double>(kSampleRate);
		const size_t maxOut = static_cast<size_t>(std::ceil(static_cast<double>(nFrames) / step)) + 4;
		if (self->rtScratch.size() < maxOut) self->rtScratch.resize(maxOut);

		size_t outCount = 0;
		double pos = self->resamplePhase;

		// Handle interpolation across buffer boundary using prevSample
		while (pos < 0.0 && outCount < maxOut) {
			const float s0 = self->hasPrevSample ? self->prevSample : readMono(0);
			const float s1 = readMono(0);
			const double frac = pos + 1.0;
			self->rtScratch[outCount++] = static_cast<float>(s0 + (s1 - s0) * frac);
			pos += step;
		}
		while (pos + 1.0 < static_cast<double>(nFrames) && outCount < maxOut) {
			const auto idx = static_cast<UInt32>(pos);
			const double frac = pos - static_cast<double>(idx);
			const float s0 = readMono(idx);
			const float s1 = readMono(idx + 1);
			self->rtScratch[outCount++] = static_cast<float>(s0 + (s1 - s0) * frac);
			pos += step;
		}

		self->prevSample = readMono(nFrames - 1);
		self->hasPrevSample = true;
		self->resamplePhase = pos - static_cast<double>(nFrames);

		if (outCount > 0) {
			self->ring.push(self->rtScratch.data(), outCount);
		}
		return noErr;
	}

	void startTap() {
		if (this->active) return;
		if (@available(macOS 14.2, *)) {
			this->shuttingDown.store(false, std::memory_order_relaxed);
			this->ring.reset();
			this->dsp.reset();
			this->resamplePhase = 0.0;
			this->hasPrevSample = false;
			this->last50.fill(0.0);
			this->last24.fill(0.0);
			this->last50Zero = true;
			this->last24Zero = true;

			CATapDescription* desc = [[CATapDescription alloc] initMonoGlobalTapButExcludeProcesses:@[]];
			desc.name = @"Quickshell Audio Tap";
			desc.UUID = [NSUUID UUID];
			desc.muteBehavior = CATapUnmuted;
			desc.privateTap = YES;

			AudioObjectID newTap = kAudioObjectUnknown;
			OSStatus err = AudioHardwareCreateProcessTap(desc, &newTap);
			if (err != noErr || newTap == kAudioObjectUnknown) {
				qWarning() << "AudioTap: AudioHardwareCreateProcessTap failed:" << err;
				if (!this->permissionDenied) {
					this->permissionDenied = true;
					emit this->q->permissionDeniedChanged();
				}
				return;
			}

			AudioStreamBasicDescription asbd {};
			UInt32 asbdSize = sizeof(asbd);
			AudioObjectPropertyAddress fmtAddr {
			    kAudioTapPropertyFormat,
			    kAudioObjectPropertyScopeGlobal,
			    kAudioObjectPropertyElementMain,
			};
			if (AudioObjectGetPropertyData(newTap, &fmtAddr, 0, nullptr, &asbdSize, &asbd) != noErr) {
				asbd.mSampleRate = 48000.0;
				asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
				asbd.mChannelsPerFrame = 1;
				asbd.mBytesPerFrame = 4;
			}

			NSString* aggUID = [NSString stringWithFormat:@"org.quickshell.audiotap.%@", NSUUID.UUID.UUIDString];
			NSDictionary* aggDict = @{
			    @kAudioAggregateDeviceNameKey: @"Quickshell Audio Tap Device",
			    @kAudioAggregateDeviceUIDKey: aggUID,
			    @kAudioAggregateDeviceIsPrivateKey: @YES,
			    @kAudioAggregateDeviceTapAutoStartKey: @YES,
			    @kAudioAggregateDeviceTapListKey: @[
			        @{
			            @kAudioSubTapUIDKey: desc.UUID.UUIDString,
			            @kAudioSubTapDriftCompensationKey: @YES,
			        }
			    ],
			};

			AudioDeviceID newAgg = kAudioObjectUnknown;
			err = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)aggDict, &newAgg);
			if (err != noErr || newAgg == kAudioObjectUnknown) {
				qWarning() << "AudioTap: AudioHardwareCreateAggregateDevice failed:" << err;
				AudioHardwareDestroyProcessTap(newTap);
				return;
			}

			// Re-read stream format from the aggregate device's input scope if available
			AudioStreamBasicDescription devAsbd {};
			UInt32 devAsbdSize = sizeof(devAsbd);
			AudioObjectPropertyAddress devFmtAddr {
			    kAudioDevicePropertyStreamFormat,
			    kAudioDevicePropertyScopeInput,
			    kAudioObjectPropertyElementMain,
			};
			if (AudioObjectGetPropertyData(newAgg, &devFmtAddr, 0, nullptr, &devAsbdSize, &devAsbd) == noErr
			    && devAsbd.mSampleRate > 0)
			{
				asbd = devAsbd;
			}
			this->tapAsbd = asbd;

			// Request a low IO buffer size (~5.3 ms @ 48 kHz) so 120 Hz hops arrive smoothly.
			UInt32 desiredBufFrames = 256;
			AudioObjectPropertyAddress bufAddr {
			    kAudioDevicePropertyBufferFrameSize,
			    kAudioObjectPropertyScopeGlobal,
			    kAudioObjectPropertyElementMain,
			};
			Boolean bufSettable = false;
			if (AudioObjectIsPropertySettable(newAgg, &bufAddr, &bufSettable) == noErr && bufSettable) {
				AudioObjectSetPropertyData(newAgg, &bufAddr, 0, nullptr, sizeof(desiredBufFrames), &desiredBufFrames);
			}

			AudioDeviceIOProcID newProc = nullptr;
			err = AudioDeviceCreateIOProcID(newAgg, &Impl::ioProc, this, &newProc);
			if (err != noErr || newProc == nullptr) {
				qWarning() << "AudioTap: AudioDeviceCreateIOProcID failed:" << err;
				AudioHardwareDestroyAggregateDevice(newAgg);
				AudioHardwareDestroyProcessTap(newTap);
				return;
			}

			err = AudioDeviceStart(newAgg, newProc);
			if (err != noErr) {
				qWarning() << "AudioTap: AudioDeviceStart failed:" << err;
				AudioDeviceDestroyIOProcID(newAgg, newProc);
				AudioHardwareDestroyAggregateDevice(newAgg);
				AudioHardwareDestroyProcessTap(newTap);
				if (!this->permissionDenied) {
					this->permissionDenied = true;
					emit this->q->permissionDeniedChanged();
				}
				return;
			}

			this->tapID = newTap;
			this->aggDeviceID = newAgg;
			this->ioProcID = newProc;
			this->active = true;
			if (this->permissionDenied) {
				this->permissionDenied = false;
				emit this->q->permissionDeniedChanged();
			}
			emit this->q->activeChanged();

			this->startDspTimer();
		}
	}

	void stopTap() {
		if (!this->active) return;
		this->active = false;
		this->shuttingDown.store(true, std::memory_order_release);
		this->generation.fetch_add(1, std::memory_order_relaxed);

		if (this->dspTimer != nullptr) {
			dispatch_source_cancel(this->dspTimer);
			this->dspTimer = nullptr;
		}

		if (this->aggDeviceID != kAudioObjectUnknown && this->ioProcID != nullptr) {
			AudioDeviceStop(this->aggDeviceID, this->ioProcID);
			AudioDeviceDestroyIOProcID(this->aggDeviceID, this->ioProcID);
			this->ioProcID = nullptr;
		}
		if (this->aggDeviceID != kAudioObjectUnknown) {
			AudioHardwareDestroyAggregateDevice(this->aggDeviceID);
			this->aggDeviceID = kAudioObjectUnknown;
		}
		if (this->tapID != kAudioObjectUnknown) {
			if (@available(macOS 14.2, *)) {
				AudioHardwareDestroyProcessTap(this->tapID);
			}
			this->tapID = kAudioObjectUnknown;
		}

		// Clear published band arrays so consumers drop to idle cleanly
		if (!this->bands50.isEmpty()) {
			this->bands50.clear();
			emit this->q->bands50Changed();
		}
		if (!this->bands24.isEmpty()) {
			this->bands24.clear();
			emit this->q->bands24Changed();
		}
		emit this->q->activeChanged();
	}

	void startDspTimer() {
		if (this->dspQueue == nullptr) {
			this->dspQueue = dispatch_queue_create("org.quickshell.audiotap.dsp", DISPATCH_QUEUE_SERIAL);
		}
		const int gen = this->generation.load(std::memory_order_relaxed);
		QPointer<AudioTap> qPtr(this->q);

		this->dspTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, this->dspQueue);
		dispatch_source_set_timer(
		    this->dspTimer,
		    dispatch_time(DISPATCH_TIME_NOW, 8333333ULL),
		    8333333ULL,
		    1000000ULL
		);

		dispatch_source_set_event_handler(this->dspTimer, ^{
			if (this->shuttingDown.load(std::memory_order_acquire)) return;

			const bool want50 = this->demand50.load(std::memory_order_relaxed) > 0;
			const bool want24 = this->demand24.load(std::memory_order_relaxed) > 0;
			const bool wantAn = this->demandAn.load(std::memory_order_relaxed) > 0;

			std::array<float, kHop> hop {};
			int processed = 0;
			// Drain up to 8 hops per tick so we never build latency
			while (processed < 8 && this->ring.pop(hop.data(), kHop)) {
				++processed;
				auto res = this->dsp.processHop(hop.data(), want50, want24, wantAn);

				QList<double> out50;
				bool emit50 = false;
				if (want50) {
					bool allZero = true;
					for (int i = 0; i < kBands50; ++i) {
						const double v = std::round(res.b50[i] * 10.0) / 10.0;
						if (v > 0.0) allZero = false;
						this->last50[i] = v;
					}
					if (!(allZero && this->last50Zero)) {
						this->last50Zero = allZero;
						out50.reserve(kBands50);
						for (int i = 0; i < kBands50; ++i) out50.append(this->last50[i]);
						emit50 = true;
					}
				}

				QList<double> out24;
				bool emit24 = false;
				if (want24) {
					bool allZero = true;
					for (int i = 0; i < kBands24; ++i) {
						const double v = res.b24[i];
						if (v > 0.0) allZero = false;
						this->last24[i] = v;
					}
					if (!(allZero && this->last24Zero)) {
						this->last24Zero = allZero;
						out24.reserve(kBands24);
						for (int i = 0; i < kBands24; ++i) out24.append(this->last24[i]);
						emit24 = true;
					}
				}

				const bool emitAn = wantAn && !res.analyzer.isEmpty();
				if (!emit50 && !emit24 && !emitAn) continue;

				QVariantMap frame = std::move(res.analyzer);
				QMetaObject::invokeMethod(
				    QCoreApplication::instance(),
				    [this, qPtr, gen, emit50, out50, emit24, out24, emitAn, frame]() {
					    if (qPtr.isNull() || !this->active) return;
					    if (this->generation.load(std::memory_order_relaxed) != gen) return;
					    if (emit50) {
						    this->bands50 = out50;
						    emit qPtr->bands50Changed();
					    }
					    if (emit24) {
						    this->bands24 = out24;
						    emit qPtr->bands24Changed();
					    }
					    if (emitAn) {
						    emit qPtr->analyzerFrame(frame);
					    }
				    },
				    Qt::QueuedConnection
				);
			}
		});
		dispatch_resume(this->dspTimer);
	}

	void sync() {
		if (this->wanted()) {
			this->startTap();
		} else {
			this->stopTap();
		}
	}
};

AudioTap::AudioTap(QObject* parent): QObject(parent), d(std::make_unique<Impl>()) {
	this->d->q = this;
}

AudioTap::~AudioTap() {
	this->d->stopTap();
}

bool AudioTap::supported() const {
	if (@available(macOS 14.2, *)) {
		return true;
	}
	return false;
}

bool AudioTap::active() const { return this->d->active; }
bool AudioTap::permissionDenied() const { return this->d->permissionDenied; }
QList<double> AudioTap::bands50() const { return this->d->bands50; }
QList<double> AudioTap::bands24() const { return this->d->bands24; }

void AudioTap::demandBands50(int delta) {
	const int next = std::max(0, this->d->demand50.load(std::memory_order_relaxed) + delta);
	this->d->demand50.store(next, std::memory_order_relaxed);
	if (next == 0 && !this->d->bands50.isEmpty()) {
		this->d->bands50.clear();
		emit this->bands50Changed();
	}
	this->d->sync();
}

void AudioTap::demandBands24(int delta) {
	const int next = std::max(0, this->d->demand24.load(std::memory_order_relaxed) + delta);
	this->d->demand24.store(next, std::memory_order_relaxed);
	if (next == 0 && !this->d->bands24.isEmpty()) {
		this->d->bands24.clear();
		emit this->bands24Changed();
	}
	this->d->sync();
}

void AudioTap::demandAnalyzer(int delta) {
	const int next = std::max(0, this->d->demandAn.load(std::memory_order_relaxed) + delta);
	this->d->demandAn.store(next, std::memory_order_relaxed);
	this->d->sync();
}

} // namespace qs::cocoa
