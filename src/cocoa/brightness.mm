#include "brightness.hpp"

#import <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>
#include <algorithm>
#include <cmath>
#include <qtimer.h>

namespace qs::cocoa {

Brightness::Brightness(QObject* parent): QObject(parent) {
	this->mDisplayServices = dlopen(
	    "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
	    RTLD_LAZY
	);
	if (this->mDisplayServices != nullptr) {
		this->mGetBrightness = reinterpret_cast<int (*)(uint32_t, float*)>(
		    dlsym(this->mDisplayServices, "DisplayServicesGetBrightness")
		);
		this->mSetBrightness = reinterpret_cast<int (*)(uint32_t, float)>(
		    dlsym(this->mDisplayServices, "DisplayServicesSetBrightness")
		);
	}
	this->mSupported = (this->mGetBrightness != nullptr && this->mSetBrightness != nullptr);

	this->refresh();

	auto* timer = new QTimer(this);
	timer->setInterval(1000);
	connect(timer, &QTimer::timeout, this, &Brightness::refresh);
	timer->start();
}

Brightness::~Brightness() {
	if (this->mDisplayServices != nullptr) {
		dlclose(this->mDisplayServices);
		this->mDisplayServices = nullptr;
	}
}

void Brightness::refresh() {
	if (!this->mSupported) return;
	const auto displayId = CGMainDisplayID();
	float val = 0.0F;
	if (this->mGetBrightness(displayId, &val) == 0) {
		val = std::clamp(val, 0.0F, 1.0F);
		if (std::abs(val - this->mBrightness) > 0.005F) {
			this->mBrightness = val;
			emit this->brightnessChanged();
		}
	}
}

void Brightness::setBrightness(float val) {
	if (!this->mSupported) return;
	val = std::clamp(val, 0.0F, 1.0F);
	const auto displayId = CGMainDisplayID();
	if (this->mSetBrightness(displayId, val) == 0) {
		this->mBrightness = val;
		emit this->brightnessChanged();
	}
}

void Brightness::increment(float step) {
	this->setBrightness(std::min(1.0F, this->mBrightness + step));
}

void Brightness::decrement(float step) {
	this->setBrightness(std::max(0.0F, this->mBrightness - step));
}

} // namespace qs::cocoa
