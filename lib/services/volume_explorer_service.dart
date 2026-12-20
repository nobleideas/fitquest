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
  double get averageWeight =>
      sets.fold<double>(0, (sum, set) => sum + set.weight) / sets.length;
}

/// Unique alternatives arranged in ascending average set weight.
/// Offset 0 is the balanced choice; negative/positive offsets are distinct
/// lighter/heavier choices relative to that choice, not percentages.
class VolumeVariations {
  final List<VolumeAlternative> lighter;
  final VolumeAlternative balanced;
  final List<VolumeAlternative> heavier;

  VolumeVariations({
    required List<VolumeAlternative> lighter,
    required this.balanced,
    required List<VolumeAlternative> heavier,
  }) : lighter = List.unmodifiable(lighter),
       heavier = List.unmodifiable(heavier);

  int get minOffset => -lighter.length;
  int get maxOffset => heavier.length;
  int get count => lighter.length + 1 + heavier.length;

  VolumeAlternative atOffset(int offset) {
    if (offset < minOffset || offset > maxOffset) {
      throw RangeError.range(offset, minOffset, maxOffset, 'offset');
    }
    if (offset < 0) return lighter[offset + lighter.length];
    if (offset > 0) return heavier[offset - 1];
    return balanced;
  }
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

  /// A canonical signature ignores set display order but preserves every
  /// weight/repetition pairing, including repeated sets.
  static String _signature(VolumeAlternative candidate) {
    final pairs = candidate.sets
        .map((set) => '${_units(set.weight)}:${set.reps}').toList()..sort();
    return pairs.join('|');
  }

  /// Generate a finite menu using the existing solver with 1% internal
  /// adjustment steps. Rounded duplicates are discarded. Each available
  /// slider position represents a different set routine. No artificial
  /// permutations, new weights outside the 25% bound, or extra sets.
  ///
  /// The center favors the historical average reps per set, then familiar
  /// loads and small volume overshoot. It can move when the target changes.
  /// At the original target with the original set count, the historical
  /// workout itself is the center.
  static VolumeVariations? generateVariations({
    required List<VolumeSet> actual,
    required int setAdjustment,
    int volumeIncreaseBasisPoints = 0,
    int maxRepsPerSet = 30,
  }) {
    if (actual.isEmpty || !actual.every(isValid) ||
        actual.any((set) => set.weight <= 0) ||
        setAdjustment < -1 || setAdjustment > 1 ||
        actual.length + setAdjustment < 1 ||
        volumeIncreaseBasisPoints < 0 || volumeIncreaseBasisPoints > 1000 ||
        maxRepsPerSet < 1) {
      return null;
    }

    final candidates = <VolumeAlternative>[];
    final signatures = <String>{};
    final historicalAvgWeight =
        actual.fold<double>(0, (sum, set) => sum + set.weight) / actual.length;
    final historicalAvgReps =
        actual.fold<int>(0, (sum, set) => sum + set.reps) / actual.length;

    for (var pct = -25; pct <= 25; pct++) {
      final candidate = calculate(
        actual: actual,
        weightAdjustmentPercent: pct,
        setAdjustment: setAdjustment,
        volumeIncreaseBasisPoints: volumeIncreaseBasisPoints,
        maxRepsPerSet: maxRepsPerSet,
      );
      if (candidate == null) continue;

      // The old solver rounds to equipment increments. The new menu also
      // enforces the actual weight bounds after rounding. The solver's
      // result still has source order, so compare corresponding sets.
      var withinBounds = true;
      for (var i = 0; i < candidate.sets.length; i++) {
        final source = actual[math.min(i, actual.length - 1)];
        final original = _units(source.weight);
        final adjusted = _units(candidate.sets[i].weight);
        if (adjusted * 4 < original * 3 || adjusted * 4 > original * 5) {
          withinBounds = false;
          break;
        }
      }
      if (!withinBounds || !signatures.add(_signature(candidate))) continue;
      candidates.add(candidate);
    }

    if (candidates.isEmpty) return null;

    double balanceScore(VolumeAlternative candidate) {
      final averageReps = candidate.totalReps / candidate.sets.length;
      final repDifference = (averageReps - historicalAvgReps).abs();
      final relativeWeightDifference =
          (candidate.averageWeight - historicalAvgWeight).abs() /
              historicalAvgWeight;
      final overshoot = math.max(0.0, candidate.volume - candidate.targetVolume);
      // Scale-independent scoring: a one-rep average change is more costly
      // than a modest proportional load change, with overshoot penalized in
      // equivalent historical-average-weight rep units.
      return repDifference + 4 * relativeWeightDifference +
          overshoot / historicalAvgWeight;
    }

    var balanced = candidates.first;
    if (volumeIncreaseBasisPoints == 0 && setAdjustment == 0) {
      // Keep the exact recorded pairing as the center, even if an internal
      // rounding step yielded another equal-volume routine.
      balanced = calculate(actual: actual, weightAdjustmentPercent: 0,
          setAdjustment: 0, maxRepsPerSet: maxRepsPerSet)!;
    } else {
      for (final candidate in candidates.skip(1)) {
        if (balanceScore(candidate) < balanceScore(balanced)) {
          balanced = candidate;
        }
      }
    }

    candidates.sort((a, b) => a.averageWeight.compareTo(b.averageWeight));
    final balancedSignature = _signature(balanced);
    final lighter = <VolumeAlternative>[];
    final heavier = <VolumeAlternative>[];
    for (final candidate in candidates) {
      if (_signature(candidate) == balancedSignature) continue;
      if (candidate.averageWeight < balanced.averageWeight) {
        lighter.add(candidate);
      } else if (candidate.averageWeight > balanced.averageWeight) {
        heavier.add(candidate);
      }
    }

    return VolumeVariations(
      lighter: lighter.skip(math.max(0, lighter.length - 5)).toList(),
      balanced: balanced,
      heavier: heavier.take(5).toList(),
    );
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
    int volumeIncreaseBasisPoints = 0,
    int maxRepsPerSet = 30,
  }) {
    if (actual.isEmpty || !actual.every(isValid) ||
        volumeIncreaseBasisPoints < 0 || volumeIncreaseBasisPoints > 1000 ||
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
    final historicalUnits = List.generate(actual.length,
        (i) => originalUnits[i] * actual[i].reps).fold<int>(0, (a, b) => a + b);
    if (historicalUnits <= 0) return null;
    // Round UP to the next thousandth, so progression never undercuts the
    // user's selected minimum. Basis points represent 0–10% (0–1000).
    final targetUnits =
        (historicalUnits * (10000 + volumeIncreaseBasisPoints) + 9999) ~/ 10000;
    final target = targetUnits / _scale;
    if (weightAdjustmentPercent == 0 && setAdjustment == 0 &&
        volumeIncreaseBasisPoints == 0) {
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

    // Prefer a finishing rep when available, but prioritize the original
    // rep pattern among finishing choices. Minimize overshoot on ties.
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
        final deficit = ideal[i] - reps[i];
        final bestDeficit = ideal[best] - reps[best];
        if ((finishes && !bestFinishes) ||
            (finishes && bestFinishes &&
                (deficit > bestDeficit + 1e-9 ||
                    ((deficit - bestDeficit).abs() <= 1e-9 &&
                        weights[i] < weights[best]))) ||
            (!finishes && !bestFinishes && deficit > bestDeficit)) {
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
    // Only accept transfers that do not increase the combined squared
    // deviation from the scaled historical rep pattern.
    while (current > targetUnits) {
      int? from;
      int? to;
      var bestReduction = 0;
      for (var i = 0; i < count; i++) {
        if (reps[i] <= 1) continue;
        for (var j = 0; j < count; j++) {
          if (reps[j] >= cap) continue;
          final fromDeviation = reps[i] - ideal[i];
          final toDeviation = reps[j] - ideal[j];
          // Moving one rep improves or preserves squared error exactly
          // when the donor's deviation exceeds the receiver's by >= 1.
          if (fromDeviation - toDeviation < 1 - 1e-9) continue;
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
