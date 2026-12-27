// Pure desktop input helpers (no Flutter widgets), kept separate so the
// stepping rules of the mouse wheel / keyboard can be unit tested.

// Column count after one mouse wheel notch with Ctrl held. The mosaic has a
// minimum and maximum, so the caller passes the same bounds as the setting.
double adjustDesktopColumns(double current, double wheelDelta, {double min = 1, double max = 16}) {
  if (wheelDelta == 0) return current.clamp(min, max).toDouble();
  final next = current + (wheelDelta > 0 ? 0.25 : -0.25);
  return next.clamp(min, max).toDouble();
}

// Player volume, 0..100 as libmpv/media_kit number it.
double clampDesktopVolume(double value) => value.clamp(0.0, 100.0).toDouble();

double stepDesktopVolume(double current, double delta) => clampDesktopVolume(current + delta);

// The next playback rate in `speeds`, walking from the current one. Returns
// `current` when it already sits at the end of the list.
double stepDesktopSpeed(double current, List<double> speeds, {required bool up}) {
  if (speeds.isEmpty) return current;
  if (up) {
    for (final speed in speeds) {
      if (speed > current + 0.001) return speed;
    }
    return current;
  }
  for (final speed in speeds.reversed) {
    if (speed < current - 0.001) return speed;
  }
  return current;
}

// Seek step for the arrow keys: Shift = 1 s (frame-like precision), Ctrl = 30 s
// (jump), plain = 5 s.
int desktopSeekDeltaMs({required bool fine, required bool large}) => large ? 30000 : (fine ? 1000 : 5000);
