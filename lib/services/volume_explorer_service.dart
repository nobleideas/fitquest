import 'dart:math' as math;

/// One recorded weight/repetition set. Units are the user's existing units.
class VolumeSet {
  final double weight;
  final int reps;

  const VolumeSet({required this.weight, required this.reps});

  double get volume => weight * reps;
}

/// A historical reference is independent of graph selection and today's sets.
class HistoricalVolumeReference {
  final String dayKey;
  final List<VolumeSet> sets;

  HistoricalVolumeReference(this.dayKey, List<VolumeSet> sets)
      : sets = List.unmodifiable(sets);

  VolumeSet? setAt(int index) =>
      index >= 0 && index < sets.length ? sets[index] : null;
}

class VolumeAlternative {
  final List<VolumeSet> sets;
  final double weightIncrement;
  final double targetVolume;

  VolumeAlternative({
    required List<VolumeSet> sets,
    required this.weightIncrement,
    required this.targetVolume,
  }) : sets = List.unmodifiable(sets);

  double get volume => VolumeExplorerService.totalVolume(sets);
  int get totalReps => sets.fold(0, (sum, set) => sum + set.reps);
}

/// Pure local calculation; no database, Flutter, or strength prediction.
class VolumeExplorerService {
  // Integer thousandths avoid rounding the volume below the target.
  static const int _scale = 1000;

  static double totalVolume(Iterable<VolumeSet> sets) =>
      sets.fold(0.0, (sum, set) => sum + set.volume);

  static bool isValid(VolumeSet set) =>
      set.weight.isFinite && set.weight >= 0 && set.reps > 0 &&
      set.volume.isFinite;

  /// Only strictly earlier workout dates qualify, including when backlogging.
  /// Equal volumes prefer the most recent date.
  static HistoricalVolumeReference? bestHistoricalReference({
    required String activeDayKey,
    required Map<String, List<VolumeSet>> byDay,
  }) {
    final keys = byDay.keys.where((key) => key.compareTo(activeDayKey) < 0)
        .toList()..sort((a, b) => b.compareTo(a));
    HistoricalVolumeReference? best;
    double bestVolume = -1;
    for (final key in keys) {
      final sets = byDay[key]!;
      if (sets.isEmpty || !sets.every(isValid)) continue;
      final volume = totalVolume(sets);
      if (volume.isFinite && volume > bestVolume) {
        bestVolume = volume;
        best = HistoricalVolumeReference(key, sets);
      }
    }
    return best;
  }

  /// After the historical sets are exhausted, repeat the last set actually
  /// saved for this active date. No reference means no automatic entry.
  static VolumeSet? nextAutofill({
    required HistoricalVolumeReference? reference,
    required List<VolumeSet> completed,
  }) {
    if (reference == null) return null;
    return reference.setAt(completed.length) ??
        (completed.isEmpty ? null : completed.last);
  }

  static int _units(double weight) => (weight * _scale).round();

  /// Infer an increment from the selected workout, not a universal assumption
  /// about pounds or kilograms. Small weights use smaller increments.
  static int _increment(List<int> weights) {
    final smallest = weights.reduce(math.min);
    for (final candidate in [5000, 2500, 1000, 500, 250, 100, 50, 10, 1]) {
      if (candidate * 2 <= smallest &&
          weights.every((weight) => weight % candidate == 0)) {
        return candidate;
      }
    }
    return 1;
  }

  /// Keep source order. +1 repeats the final source set; -1 removes the final
  /// source set. Scale reps around the historical pattern, then make small
  /// whole-rep corrections to hit or exceed the source volume.
  ///
  /// Returns null instead of offering a lower-volume or impractical option.
  /// At 0% and the same set count, returns the original sets unchanged.
  static VolumeAlternative? calculate({
    required List<VolumeSet> actual,
    required int weightAdjustmentPercent,
    required int setAdjustment,
    int maxRepsPerSet = 30,
  }) {
    if (actual.isEmpty || !actual.every(isValid) ||
        weightAdjustmentPercent < -25 || weightAdjustmentPercent > 25 ||
        setAdjustment < -1 || setAdjustment > 1 || maxRepsPerSet < 1 ||
        actual.length + setAdjustment < 1) return null;

    // A bodyweight-only/zero-load record has no meaningful external volume
    // to conserve. Leave its actual set breakdown available in the UI.
    if (actual.any((set) => set.weight <= 0)) return null;
    final originalUnits = actual.map((set) => _units(set.weight)).toList();
    // Do not silently change an unusually precise historical weight.
    if (actual.asMap().entries.any((entry) =>
        (entry.value.weight - originalUnits[entry.key] / _scale).abs() > 1e-9)) {
      return null;
    }
    if (originalUnits.any((weight) => weight <= 0)) return null;
    final increment = _increment(originalUnits);
    final targetUnits = List.generate(actual.length,
        (i) => originalUnits[i] * actual[i].reps).fold<int>(0, (a, b) => a + b);
    if (targetUnits <= 0) return null;
    final target = targetUnits / _scale;
    if (weightAdjustmentPercent == 0 && setAdjustment == 0) {
      return VolumeAlternative(sets: actual,
          weightIncrement: increment / _scale, targetVolume: target);
    }

    final count = actual.length + setAdjustment;
    final source = List.generate(count, (i) => actual[math.min(i, actual.length - 1)]);
    final weights = source.map((set) {
      if (weightAdjustmentPercent == 0) return _units(set.weight);
      final adjusted = _units(set.weight) * (100 + weightAdjustmentPercent) / 100;
      return math.max(increment, (adjusted / increment).round() * increment);
    }).toList();
    final cap = math.max(maxRepsPerSet, actual.map((set) => set.reps).reduce(math.max));
    final maxVolume = weights.fold<int>(0, (sum, weight) => sum + weight * cap);
    if (maxVolume < targetUnits) return null;

    final baseline = List.generate(count, (i) => weights[i] * source[i].reps)
        .fold<int>(0, (a, b) => a + b);
    final ratio = targetUnits / baseline;
    final ideal = List.generate(count, (i) => source[i].reps * ratio);
    final reps = ideal.map((value) => value.floor().clamp(1, cap).toInt()).toList();
    int volume() => List.generate(count, (i) => weights[i] * reps[i])
        .fold<int>(0, (a, b) => a + b);
    var current = volume();

    // Prefer a finishing rep with the smallest overshoot when available;
    // otherwise move towards the original rep pattern, one rep at a time.
    while (current < targetUnits) {
      int? best;
      for (var i = 0; i < count; i++) {
        if (reps[i] >= cap) continue;
        if (best == null) {
          best = i;
          continue;
        }
        final finishes = current + weights[i] >= targetUnits;
        final bestFinishes = current + weights[best] >= targetUnits;
        if ((finishes && !bestFinishes) ||
            (finishes && bestFinishes && weights[i] < weights[best]) ||
            (!finishes && !bestFinishes &&
                ideal[i] - reps[i] > ideal[best] - reps[best])) {
          best = i;
        }
      }
      if (best == null) return null;
      reps[best]++;
      current += weights[best];
    }

    // Remove avoidable excess reps without crossing below the target.
    while (true) {
      int? best;
      for (var i = 0; i < count; i++) {
        if (reps[i] <= 1 || current - weights[i] < targetUnits) continue;
        if (best == null || weights[i] > weights[best]) best = i;
      }
      if (best == null) break;
      reps[best]--;
      current -= weights[best];
    }

    // A rep moved from a heavier set to a lighter set can reduce
    // overshoot without losing a rep or falling below the threshold.
    while (current > targetUnits) {
      int? from;
      int? to;
      var bestReduction = 0;
      for (var i = 0; i < count; i++) {
        if (reps[i] <= 1) continue;
        for (var j = 0; j < count; j++) {
          if (reps[j] >= cap) continue;
          final reduction = weights[i] - weights[j];
          if (reduction > bestReduction &&
              current - reduction >= targetUnits) {
            from = i;
            to = j;
            bestReduction = reduction;
          }
        }
      }
      if (from == null || to == null) break;
      reps[from]--;
      reps[to]++;
      current -= bestReduction;
    }

    final result = List.generate(count,
        (i) => VolumeSet(weight: weights[i] / _scale, reps: reps[i]));
    if (current < targetUnits) return null;
    return VolumeAlternative(sets: result,
        weightIncrement: increment / _scale, targetVolume: target);
  }
}
