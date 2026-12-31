import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../theme/fitquest_theme.dart';
import '../services/suggestion_service.dart';
import '../services/workout_date_service.dart';
import '../services/muscle_exercise_position_service.dart';
import '../services/friend_profile_service.dart';
import 'exercise_session_page.dart';
import 'friend_profile_page.dart';
import 'meal_tracker_page.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => HomePageState();
}

class DayWorkoutSummary {
  final DateTime day;
  final String userId;
  final String username;
  final bool isCurrentUser;
  final List<String> exerciseNames;
  final Map<String, int> exerciseSetCountsByName;
  final Map<String, int> muscleGroupCounts;
  final String dayTypeLabel;
  final int workoutDurationMinutes;
  final DateTime sortTime;

  DayWorkoutSummary({
    required this.day,
    required this.userId,
    required this.username,
    required this.isCurrentUser,
    required this.exerciseNames,
    required this.exerciseSetCountsByName,
    required this.muscleGroupCounts,
    required this.dayTypeLabel,
    required this.workoutDurationMinutes,
    required this.sortTime,
  });

  String get displayOwner {
    if (isCurrentUser) return 'You';
    final clean = username.trim();
    if (clean.isEmpty) return 'Friend';
    return clean.startsWith('@') ? clean : '@$clean';
  }
}


enum WorkoutFilter { all, push, pull, legs, core }

class HomePageState extends State<HomePage> with WidgetsBindingObserver {
  final supabase = Supabase.instance.client;

  bool isLoading = true;
  List<DayWorkoutSummary> workoutFeed = [];

  WorkoutFilter _selectedFilter = WorkoutFilter.all;
  bool _showFriends = true;

  final WorkoutDateService _workoutDateService = WorkoutDateService.instance;

  final FriendProfileService _friendProfileService = FriendProfileService();

  bool _isSubmittingReport = false;
  final TextEditingController _reportController = TextEditingController();
  String _reportType = 'bug';

  String? _username;

  // -------- Suggestion state (minimal + clean) --------
  final SuggestedDayTypeChoice _defaultChoice = SuggestedDayTypeChoice.auto;
  SuggestedRoutine? _suggestedRoutine;
  bool _isSuggesting = false;
  // Most recent muscle-group position for each exercise in the suggested routine.
  final Map<String, int> _lastCompletedPositionByExercise = {};
  int _positionLookupGeneration = 0;

  int _lastSuggestedMinutes = 30;
  int _cardioMinutes = 0;
  Map<String, dynamic>? _cardioExercise;

  // Keeps individual exercise shuffles from repeating the same replacements
  // until every valid same-muscle replacement has been offered.
  final Map<String, Set<String>> _individualRandomizeHistoryBySlot = {};

  // ---------- Persisted suggestion ----------
  static const String _prefsKeySuggestedRoutine = 'home.suggested_routine.v1';
  static const String _prefsKeyLastSuggestedMinutes =
      'home.last_suggested_minutes.v1';

  // For "close app" warning (Android back / system navigation)
  bool _didShowCloseWarningThisSession = false;

  SuggestionService get _suggestionService => SuggestionService(supabase);

  Future<void> refresh() async {
    await _loadRecentExercises();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _workoutDateService.selectedDate.addListener(_onWorkoutDateChanged);

    // Load persisted suggestion first, then load summary.
    _restoreSuggestedRoutineFromPrefs();
    _loadRecentExercises();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _workoutDateService.selectedDate.removeListener(_onWorkoutDateChanged);
    _reportController.dispose();
    super.dispose();
  }

  // If app is backgrounded / detached, keep the latest suggestion saved.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _persistSuggestedRoutineToPrefs();
    }
  }

  void _onWorkoutDateChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _startBacklogWorkout() async {
    final today = DateUtils.dateOnly(DateTime.now());
    final selected = await showDatePicker(
      context: context,
      initialDate: _workoutDateService.selectedDate.value ??
          today.subtract(const Duration(days: 1)),
      firstDate: DateTime(2000),
      lastDate: today.subtract(const Duration(days: 1)),
      helpText: 'Select the date of your past workout',
    );
    if (selected == null || !mounted) return;
    _workoutDateService.startBacklog(selected);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Backlog mode: ${_formatDate(selected)}')),
    );
  }

  void _finishBacklogWorkout() {
    _workoutDateService.finishBacklog();
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Backlog finished. Back to today.')),
    );
    _loadRecentExercises();
  }

  Widget _buildBacklogStatus() {
    final selected = _workoutDateService.selectedDate.value;
    if (selected == null) return const SizedBox.shrink();
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Backlog Workout • ${_formatDate(selected)}',
                style: const TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 6),
            const Text('Workouts you log while backlog mode is active will use this date once the workout pages and session service are updated.'),
            const SizedBox(height: 8),
            FilledButton.icon(
              onPressed: _finishBacklogWorkout,
              icon: const Icon(Icons.check_circle_outline),
              label: const Text('Finish Backlog'),
            ),
          ],
        ),
      ),
    );
  }

  // ===================== Persistence helpers =====================

  Map<String, dynamic> _routineToJson(SuggestedRoutine r) {
    return {
      'minutes': r.minutes,
      if (_cardioMinutes > 0) ...{
        'cardioMinutes': _cardioMinutes,
        'cardioExercise': _cardioExercise,
        'cardioOwner': supabase.auth.currentUser?.id,
      },
      'dayType': r.dayType.name, // Stable workout type enum name
      'message': r.message,
      'exercises': r.exercises, // already List<Map<String,dynamic>>
      'saved_at_utc': DateTime.now().toUtc().toIso8601String(),
    };
  }

  SuggestedRoutine? _routineFromJson(Map<String, dynamic> json) {
    try {
      final minutes = (json['minutes'] as num?)?.toInt() ?? 0;
      final dayTypeStr = (json['dayType'] ?? '').toString().trim();
      final message = (json['message'] as String?)?.toString();

      final exRaw = json['exercises'];
      final List<Map<String, dynamic>> exercises = (exRaw is List)
          ? exRaw
                .whereType<Map>()
                .map((m) => Map<String, dynamic>.from(m))
                .toList()
          : <Map<String, dynamic>>[];

      if (minutes <= 0) return null;

      // Existing saved enum names remain valid, including older routines.
      final dayType = SuggestedDayType.values.byName(dayTypeStr);

      return SuggestedRoutine(
        minutes: minutes,
        dayType: dayType,
        exercises: exercises,
        message: (message != null && message.trim().isNotEmpty)
            ? message.trim()
            : null,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _restoreSuggestedRoutineFromPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();

      final lastMins = prefs.getInt(_prefsKeyLastSuggestedMinutes);
      if (lastMins != null && lastMins > 0) {
        _lastSuggestedMinutes = lastMins;
      }

      final raw = prefs.getString(_prefsKeySuggestedRoutine);
      if (raw == null || raw.trim().isEmpty) return;

      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;

      final routine = _routineFromJson(Map<String, dynamic>.from(decoded));
      if (!mounted) return;

      if (routine != null) {
        final enrichedRoutine =
            await _suggestionService.enrichRoutineVideoAvailability(routine);

        if (!mounted) return;
        final savedCardio = decoded['cardioExercise'];
        final duration = _numToInt(decoded['cardioMinutes']);
        final uid = supabase.auth.currentUser?.id;
        setState(() {
          _suggestedRoutine = enrichedRoutine;
          _cardioMinutes = uid != null && decoded['cardioOwner'] == uid && duration > 0
              ? duration : 0;
          _cardioExercise = _cardioMinutes > 0 && savedCardio is Map &&
                  savedCardio['type'] == 'cardio'
              ? Map<String, dynamic>.from(savedCardio) : null;
        });
        await _refreshSuggestedExercisePositions();
        await _persistSuggestedRoutineToPrefs();
      }
    } catch (_) {
      // ignore
    }
  }

  Future<void> _persistSuggestedRoutineToPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_prefsKeyLastSuggestedMinutes, _lastSuggestedMinutes);

      final r = _suggestedRoutine;
      if (r == null) {
        await prefs.remove(_prefsKeySuggestedRoutine);
        return;
      }

      final raw = jsonEncode(_routineToJson(r));
      await prefs.setString(_prefsKeySuggestedRoutine, raw);
    } catch (_) {
      // ignore
    }
  }

  Future<void> _clearSuggestedRoutinePersisted() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_prefsKeySuggestedRoutine);
    } catch (_) {
      // ignore
    }
  }

  // Refreshes independently of routine generation so saved suggestions and
  // individual shuffles also show up-to-date workout history.
  Future<void> _refreshSuggestedExercisePositions() async {
    final generation = ++_positionLookupGeneration;
    final routine = _suggestedRoutine;
    final user = supabase.auth.currentUser;
    if (routine == null || user == null) {
      if (mounted) setState(() => _lastCompletedPositionByExercise.clear());
      return;
    }

    final ids = routine.exercises
        .map((ex) => (ex['id'] ?? '').toString().trim())
        .where((id) => id.isNotEmpty)
        .toSet();
    final found = <String, int>{};

    // Look up the actual latest set first, including rows whose order is null.
    // Otherwise an older ordered workout can incorrectly masquerade as the
    // latest position, and un-backfilled exercises disappear from suggestions.
    final latestByExercise = <String, Map<String, dynamic>>{};
    await Future.wait(ids.map((id) async {
      try {
        final rows = await supabase
            .from('exercise_sessions')
            .select('created_at, exercise_order')
            .eq('user_id', user.id)
            .eq('exercise_id', id)
            .order('created_at', ascending: false)
            .limit(1);
        if (rows.isNotEmpty) {
          latestByExercise[id] = Map<String, dynamic>.from(rows.first);
        }
      } catch (e) {
        debugPrint('Could not load latest workout for exercise $id: $e');
      }
    }));

    // Backfill each missing local workout day only once, even when multiple
    // suggested exercises were performed on that same day.
    final daysToBackfill = <DateTime>{};
    for (final row in latestByExercise.values) {
      final order = (row['exercise_order'] as num?)?.toInt();
      if (order != null && order > 0) continue;
      final created = DateTime.tryParse((row['created_at'] ?? '').toString());
      if (created == null) continue;
      final local = created.toLocal();
      daysToBackfill.add(DateTime(local.year, local.month, local.day));
    }

    await Future.wait(daysToBackfill.map((day) async {
      try {
        final start = DateTime(day.year, day.month, day.day);
        final end = DateTime(day.year, day.month, day.day + 1);
        await supabase.rpc('backfill_exercise_orders_for_day', params: {
          'p_day_start': start.toUtc().toIso8601String(),
          'p_day_end': end.toUtc().toIso8601String(),
        });
      } catch (e) {
        debugPrint('Could not backfill exercise orders for $day: $e');
      }
    }));

    final dayCache = <String, Map<String, int>>{};
    final positionService = MuscleExercisePositionService();
    for (final entry in latestByExercise.entries) {
      final created = DateTime.tryParse((entry.value['created_at'] ?? '').toString())?.toLocal();
      if (created == null) continue;
      final day = DateTime(created.year, created.month, created.day);
      final key = '${day.year}-${day.month}-${day.day}';
      try {
        dayCache[key] ??= await positionService.positionsForDay(day);
        final position = dayCache[key]![entry.key];
        if (position != null) found[entry.key] = position;
      } catch (e) {
        debugPrint('Could not load muscle position for ${entry.key}: $e');
      }
    }

    if (!mounted || generation != _positionLookupGeneration) return;
    setState(() {
      _lastCompletedPositionByExercise
        ..clear()
        ..addAll(found);
    });
  }

  // ===================== open exercise session from suggestion =====================

  Future<void> _openExerciseSessionFromSuggestion(
    Map<String, dynamic> ex,
  ) async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => ExerciseSessionPage(exercise: ex)),
    );

    if (!mounted) return;
    await _loadRecentExercises(); // keep summary updated
    await _refreshSuggestedExercisePositions();
  }

  // ---------------- Bug/Suggestion report system ----------------

  Future<void> _openReportDialog() async {
    _reportController.clear();
    _reportType = 'bug';

    await showDialog<void>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (context, setLocal) {
          return AlertDialog(
            title: const Text('Report a bug / suggestion'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                DropdownButtonFormField<String>(
                  value: _reportType,
                  items: const [
                    DropdownMenuItem(value: 'bug', child: Text('Bug')),
                    DropdownMenuItem(
                      value: 'suggestion',
                      child: Text('Suggestion'),
                    ),
                  ],
                  onChanged: (v) {
                    if (v == null) return;
                    setLocal(() => _reportType = v);
                  },
                  decoration: const InputDecoration(
                    labelText: 'Type',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _reportController,
                  minLines: 3,
                  maxLines: 6,
                  decoration: const InputDecoration(
                    labelText: 'Describe it',
                    hintText: 'What happened? What did you expect?',
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: _isSubmittingReport
                    ? null
                    : () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
              ElevatedButton.icon(
                icon: _isSubmittingReport
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.send),
                label: const Text('Submit'),
                onPressed: _isSubmittingReport
                    ? null
                    : () async {
                        await _submitReport();
                        if (mounted) Navigator.pop(context);
                      },
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _submitReport() async {
    final user = supabase.auth.currentUser;
    if (user == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('You must be logged in to submit a report.'),
        ),
      );
      return;
    }

    final msg = _reportController.text.trim();
    if (msg.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Please enter a message.')));
      return;
    }

    setState(() => _isSubmittingReport = true);

    try {
      await supabase.from('user_reports').insert({
        'user_id': user.id,
        'type': _reportType,
        'message': msg,
      });

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Thanks! Your report was sent.')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Failed to submit report: $e')));
    } finally {
      if (mounted) setState(() => _isSubmittingReport = false);
    }
  }

  // ---------------- Username loading for share title ----------------

  Future<void> _loadUsernameIfNeeded() async {
    if (_username != null && _username!.trim().isNotEmpty) return;

    final user = supabase.auth.currentUser;
    if (user == null) return;

    try {
      final row = await supabase
          .from('profiles')
          .select('username')
          .eq('id', user.id)
          .maybeSingle();
      final name = (row?['username'] ?? '').toString().trim();
      if (name.isNotEmpty) _username = name;
    } catch (_) {}
  }

  String _shareHandle() {
    final u = (_username ?? '').trim();
    if (u.isEmpty) return '@user';
    return u.startsWith('@') ? u : '@$u';
  }

  // ---------------- Summary logic ----------------

  bool _isLegsGroup(String group) => group.trim().toLowerCase() == 'legs';
  bool _isCoreGroup(String group) => group.trim().toLowerCase() == 'core';

  String? _workoutCategory({
    required String muscleGroup,
    required String type,
  }) {
    if (_isLegsGroup(muscleGroup)) return 'Legs';
    if (_isCoreGroup(muscleGroup)) return 'Core';

    switch (type.trim().toLowerCase()) {
      case 'push':
        return 'Push';
      case 'pull':
        return 'Pull';
      default:
        return null;
    }
  }

  String _dominantWorkoutType({
    required Map<String, int> exerciseCounts,
    required Map<String, double> volumeByType,
  }) {
    const categories = ['Push', 'Pull', 'Legs', 'Core'];

    var best = 'Push';
    var bestCount = -1;
    var bestVolume = -1.0;

    for (final category in categories) {
      final count = exerciseCounts[category] ?? 0;
      final volume = volumeByType[category] ?? 0.0;

      if (count > bestCount || (count == bestCount && volume > bestVolume)) {
        best = category;
        bestCount = count;
        bestVolume = volume;
      }
    }

    return best;
  }


  String _filterLabel(WorkoutFilter filter) {
    switch (filter) {
      case WorkoutFilter.all:
        return 'All';
      case WorkoutFilter.push:
        return 'Push';
      case WorkoutFilter.pull:
        return 'Pull';
      case WorkoutFilter.legs:
        return 'Legs';
      case WorkoutFilter.core:
        return 'Core';
    }
  }

  bool _matchesWorkoutFilter(DayWorkoutSummary summary) {
    if (_selectedFilter == WorkoutFilter.all) return true;

    final label = summary.dayTypeLabel.trim().toLowerCase();

    switch (_selectedFilter) {
      case WorkoutFilter.all:
        return true;
      case WorkoutFilter.push:
        return label == 'push';
      case WorkoutFilter.pull:
        return label == 'pull';
      case WorkoutFilter.legs:
        return label == 'legs';
      case WorkoutFilter.core:
        return label == 'core';
    }
  }

  String _formatDate(DateTime d) => '${d.month}/${d.day}/${d.year}';

  List<DayWorkoutSummary> _workoutEntries() {
    final list = workoutFeed.where((summary) {
      if (!_showFriends && !summary.isCurrentUser) return false;
      return _matchesWorkoutFilter(summary);
    }).toList()
      ..sort((a, b) => b.sortTime.compareTo(a.sortTime));

    return list;
  }

  String _buildShareText(
    List<DayWorkoutSummary> entries, {
    String? titleOverride,
  }) {
    final b = StringBuffer();

    final title =
        titleOverride ??
        (_selectedFilter == WorkoutFilter.all
            ? 'Fit Quest — Workout Summary for ${_shareHandle()}'
            : 'Fit Quest — ${_filterLabel(_selectedFilter)} Workout Summary for ${_shareHandle()}');
    b.writeln(title);
    b.writeln('');

    if (entries.isEmpty) {
      b.writeln('No workouts found.');
      return b.toString().trim();
    }

    for (final s in entries) {
      final date = s.day;

      final durationText = ' • ${s.workoutDurationMinutes} min';
      b.writeln('${_formatDate(date)}$durationText — ${s.dayTypeLabel}');

      final muscles = s.muscleGroupCounts.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      if (muscles.isNotEmpty) {
        b.writeln(
          'Muscles: ${muscles.map((e) => '${e.key}(${e.value})').join(', ')}',
        );
      }

      if (s.exerciseNames.isNotEmpty) {
        b.writeln('Exercises:');
        for (final name in s.exerciseNames) {
          final sets = s.exerciseSetCountsByName[name] ?? 0;
          b.writeln('• $name ${sets}x');
        }
      }

      b.writeln('');
    }

    return b.toString().trim();
  }

  Future<void> _shareEntries(
    List<DayWorkoutSummary> entries, {
    String? subject,
  }) async {
    await _loadUsernameIfNeeded();
    final text = _buildShareText(entries);
    await Share.share(text, subject: subject ?? 'Workout Summary');
  }

  Future<void> _openSharePicker() async {
    final entries = _workoutEntries()
        .where((summary) => summary.isCurrentUser)
        .toList();
    if (entries.isEmpty) return;

    final selected = <DateTime>{};

    await showDialog<void>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (context, setLocal) {
          void toggleAll(bool select) {
            setLocal(() {
              selected.clear();
              if (select) selected.addAll(entries.map((e) => e.day));
            });
          }

          return AlertDialog(
            title: const Text('Share Completed Workouts'),
            content: SizedBox(
              width: double.maxFinite,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Select one or more days to share.',
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Filter by workout type to share a specific type of workout.',
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: const Color(0xFFE5E9F3),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      TextButton(
                        onPressed: () => toggleAll(true),
                        child: const Text('Select all'),
                      ),
                      const SizedBox(width: 8),
                      TextButton(
                        onPressed: () => toggleAll(false),
                        child: const Text('Clear'),
                      ),
                      const Spacer(),
                      Text(
                        '${selected.length}/${entries.length}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                  const Divider(height: 16),
                  Flexible(
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: entries.length,
                      itemBuilder: (context, i) {
                        final s = entries[i];
                        final day = s.day;

                        final isChecked = selected.contains(day);

                        final subtitleParts = <String>[];
                        if (s.exerciseNames.isNotEmpty) {
                          subtitleParts.add(
                            '${s.exerciseNames.length} exercises',
                          );
                        }
                        subtitleParts.add('${s.workoutDurationMinutes} min');
                        subtitleParts.add(s.dayTypeLabel);

                        return CheckboxListTile(
                          value: isChecked,
                          controlAffinity: ListTileControlAffinity.leading,
                          title: Text(_formatDate(day)),
                          subtitle: Text(subtitleParts.join(' • ')),
                          onChanged: (v) {
                            setLocal(() {
                              if (v == true) {
                                selected.add(day);
                              } else {
                                selected.remove(day);
                              }
                            });
                          },
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
              TextButton(
                onPressed: () async {
                  Navigator.pop(context);
                  await _shareEntries(
                    entries,
                    subject: 'Workout Summary',
                  );
                },
                child: const Text('Share all shown'),
              ),
              ElevatedButton.icon(
                icon: const Icon(Icons.share),
                label: const Text('Share selected'),
                onPressed: selected.isEmpty
                    ? null
                    : () async {
                        final picked = entries
                            .where((e) => selected.contains(e.day))
                            .toList();
                        Navigator.pop(context);
                        await _shareEntries(
                          picked,
                          subject: 'Workout Summary',
                        );
                      },
              ),
            ],
          );
        },
      ),
    );
  }

  double _numToDouble(dynamic v) {
    if (v == null) return 0.0;
    if (v is num) return v.toDouble();
    return double.tryParse(v.toString()) ?? 0.0;
  }

  int _numToInt(dynamic v) {
    if (v == null) return 0;
    if (v is int) return v;
    if (v is num) return v.toInt();
    return int.tryParse(v.toString()) ?? 0;
  }

  // Sum actual logging windows, not the entire span between the first and
  // last set of the calendar day. A gap of more than 60 minutes starts a
  // separate workout (for example, an AM session and a PM session).
  // A session with only one recorded set has zero measurable elapsed time.
  static const Duration _workoutInactivityGap = Duration(minutes: 60);

  int _activeWorkoutMinutes(Iterable<DateTime> timestamps) {
    final times = timestamps.toList()..sort();
    if (times.length < 2) return 0;

    var sessionStart = times.first;
    var previous = times.first;
    var total = Duration.zero;

    for (final time in times.skip(1)) {
      if (time.difference(previous) > _workoutInactivityGap) {
        total += previous.difference(sessionStart);
        sessionStart = time;
      }
      previous = time;
    }
    total += previous.difference(sessionStart);
    return total.inMinutes;
  }

  DateTime? _friendRowCreatedAtLocal(Map<String, dynamic> row) {
    final value = row['created_at'];
    if (value == null) return null;
    return DateTime.tryParse(value.toString())?.toLocal();
  }

  String _friendRowMuscleGroup(Map<String, dynamic> row) {
    final value = row['primary_muscle_group'] ??
        row['muscle_group'] ??
        row['exercise_primary_muscle_group'] ??
        row['exercise_muscle_group'];
    return (value ?? '').toString();
  }

  String _friendRowType(Map<String, dynamic> row) {
    return (row['type'] ?? row['exercise_type'] ?? '').toString();
  }

  List<DayWorkoutSummary> _buildFriendWorkoutSummaries(
    FriendWorkoutFeedData friend,
  ) {
    final byDay = <DateTime, List<Map<String, dynamic>>>{};

    for (final row in friend.history) {
      final local = _friendRowCreatedAtLocal(row);
      if (local == null) continue;

      final day = DateTime(local.year, local.month, local.day);
      byDay.putIfAbsent(day, () => <Map<String, dynamic>>[]).add(row);
    }

    final summaries = <DayWorkoutSummary>[];

    for (final entry in byDay.entries) {
      final day = entry.key;
      final rows = entry.value;

      DateTime? first;
      DateTime? last;
      final workoutTimes = <DateTime>[];

      final setsByName = <String, int>{};
      final firstTimeByName = <String, DateTime>{};
      final firstRowByName = <String, Map<String, dynamic>>{};

      final volumeByType = <String, double>{
        'Push': 0,
        'Pull': 0,
        'Legs': 0,
        'Core': 0,
      };

      for (final row in rows) {
        final local = _friendRowCreatedAtLocal(row);

        if (local != null) {
          workoutTimes.add(local);
          if (first == null || local.isBefore(first)) first = local;
          if (last == null || local.isAfter(last)) last = local;
        }

        final name = (row['exercise_name'] ?? '').toString().trim();
        if (name.isNotEmpty) {
          setsByName[name] = (setsByName[name] ?? 0) + 1;

          if (local != null) {
            final existing = firstTimeByName[name];
            if (existing == null || local.isBefore(existing)) {
              firstTimeByName[name] = local;
              firstRowByName[name] = row;
            }
          } else {
            firstRowByName.putIfAbsent(name, () => row);
          }
        }

        final mg = _friendRowMuscleGroup(row);
        final type = _friendRowType(row);
        final volume = _numToDouble(row['weight']) * _numToInt(row['reps']);
        final category = _workoutCategory(
          muscleGroup: mg,
          type: type,
        );

        if (category != null) {
          volumeByType[category] = (volumeByType[category] ?? 0) + volume;
        }
      }

      final names = setsByName.keys.toList()
        ..sort((a, b) {
          final aTime = firstTimeByName[a];
          final bTime = firstTimeByName[b];

          if (aTime == null && bTime == null) return 0;
          if (aTime == null) return 1;
          if (bTime == null) return -1;
          return aTime.compareTo(bTime);
        });

      final muscleCounts = <String, int>{};
      final exerciseCountsByType = <String, int>{
        'Push': 0,
        'Pull': 0,
        'Legs': 0,
        'Core': 0,
      };

      for (final name in names) {
        final row = firstRowByName[name];
        if (row == null) continue;

        final mg = _friendRowMuscleGroup(row);
        if (mg.trim().isNotEmpty) {
          muscleCounts[mg] = (muscleCounts[mg] ?? 0) + 1;
        }

        final category = _workoutCategory(
          muscleGroup: mg,
          type: _friendRowType(row),
        );

        if (category != null) {
          exerciseCountsByType[category] =
              (exerciseCountsByType[category] ?? 0) + 1;
        }
      }

      final label = _dominantWorkoutType(
        exerciseCounts: exerciseCountsByType,
        volumeByType: volumeByType,
      );

      final durationMinutes = _activeWorkoutMinutes(workoutTimes);

      summaries.add(
        DayWorkoutSummary(
          day: day,
          userId: friend.userId,
          username: friend.username,
          isCurrentUser: false,
          exerciseNames: names,
          exerciseSetCountsByName: setsByName,
          muscleGroupCounts: muscleCounts,
          dayTypeLabel: label,
          workoutDurationMinutes: durationMinutes,
          sortTime: last ?? first ?? day,
        ),
      );
    }

    return summaries;
  }

  Future<void> _openFriendProfile(DayWorkoutSummary summary) async {
    if (summary.isCurrentUser || summary.userId.trim().isEmpty) return;

    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => FriendProfilePage(
          friendUserId: summary.userId,
          friendUsername: summary.username,
        ),
      ),
    );
  }

  Future<void> _openMealTracker() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => const MealTrackerPage(),
      ),
    );
  }

  Future<void> _loadRecentExercises() async {
    if (!mounted) return;
    setState(() => isLoading = true);

    try {
      final user = supabase.auth.currentUser;
      if (user == null) {
        setState(() => workoutFeed = []);
        return;
      }

      await _loadUsernameIfNeeded();

      // Supabase limits the number of rows returned by a single request.
      // Because every logged set is stored as its own exercise_sessions row,
      // load the complete workout history in pages.
      final List<Map<String, dynamic>> sessions = [];
      const int pageSize = 1000;
      int from = 0;

      while (true) {
        final pageRaw = await supabase
            .from('exercise_sessions')
            .select(
              'created_at, weight, reps, exercises!inner(id, name, type, primary_muscle_group)',
            )
            .eq('user_id', user.id)
            .order('created_at', ascending: false)
            .range(from, from + pageSize - 1);

        final page = (pageRaw as List)
            .whereType<Map>()
            .map((row) => Map<String, dynamic>.from(row))
            .toList();

        sessions.addAll(page);

        if (page.length < pageSize) {
          break;
        }

        from += pageSize;
      }

      final Set<DateTime> workoutDays = {};
      final Map<DateTime, Map<String, Map<String, dynamic>>>
      uniqueExercisesByDay = {};
      final Map<DateTime, Map<String, int>> setCountsByDayByName = {};
      final Map<DateTime, Map<String, DateTime>> firstSessionByExerciseByDay = {};
      final Map<DateTime, DateTime> firstSessionLocalByDay = {};
      final Map<DateTime, DateTime> lastSessionLocalByDay = {};
      final Map<DateTime, List<DateTime>> workoutTimesByDay = {};
      final Map<DateTime, Map<String, double>> volumeByDayByType = {};

      for (final row in sessions) {
        final local = DateTime.parse(row['created_at']).toLocal();
        final day = DateTime(local.year, local.month, local.day);
        workoutDays.add(day);
        workoutTimesByDay.putIfAbsent(day, () => <DateTime>[]).add(local);

        final currentFirst = firstSessionLocalByDay[day];
        final currentLast = lastSessionLocalByDay[day];
        if (currentFirst == null || local.isBefore(currentFirst)) {
          firstSessionLocalByDay[day] = local;
        }
        if (currentLast == null || local.isAfter(currentLast)) {
          lastSessionLocalByDay[day] = local;
        }

        final w = _numToDouble(row['weight']);
        final r = _numToInt(row['reps']);
        final sessionVolume = w * r;

        final exJoined = row['exercises'];
        final Map<String, dynamic> ex = exJoined is Map
            ? Map<String, dynamic>.from(exJoined)
            : (exJoined is List && exJoined.isNotEmpty)
            ? Map<String, dynamic>.from(exJoined.first as Map)
            : <String, dynamic>{};

        if (ex.isEmpty) continue;

        uniqueExercisesByDay.putIfAbsent(day, () => {});
        setCountsByDayByName.putIfAbsent(day, () => {});
        firstSessionByExerciseByDay.putIfAbsent(day, () => {});
        volumeByDayByType.putIfAbsent(
          day,
          () => <String, double>{
            'Push': 0,
            'Pull': 0,
            'Legs': 0,
            'Core': 0,
          },
        );

        final exerciseId = ex['id'].toString();
        uniqueExercisesByDay[day]![exerciseId] = ex;

        final existingFirstExerciseSession =
            firstSessionByExerciseByDay[day]![exerciseId];
        if (existingFirstExerciseSession == null ||
            local.isBefore(existingFirstExerciseSession)) {
          firstSessionByExerciseByDay[day]![exerciseId] = local;
        }

        final exName = (ex['name'] ?? '').toString().trim();
        if (exName.isNotEmpty) {
          setCountsByDayByName[day]![exName] =
              (setCountsByDayByName[day]![exName] ?? 0) + 1;
        }

        final mg = (ex['primary_muscle_group'] ?? '').toString();
        final type = (ex['type'] ?? '').toString();
        final category = _workoutCategory(
          muscleGroup: mg,
          type: type,
        );

        if (category != null) {
          volumeByDayByType[day]![category] =
              (volumeByDayByType[day]![category] ?? 0) + sessionVolume;
        }
      }

      final orderedUniqueDays = workoutDays.toList()
        ..sort((a, b) => b.compareTo(a));

      final List<DayWorkoutSummary> ownSummaries = [];

      for (final day in orderedUniqueDays) {
        final uniqueExercises = (uniqueExercisesByDay[day] ?? {}).values
            .toList()
          ..sort((a, b) {
            final aId = (a['id'] ?? '').toString();
            final bId = (b['id'] ?? '').toString();

            final aTime = firstSessionByExerciseByDay[day]?[aId];
            final bTime = firstSessionByExerciseByDay[day]?[bId];

            if (aTime == null && bTime == null) return 0;
            if (aTime == null) return 1;
            if (bTime == null) return -1;
            return aTime.compareTo(bTime);
          });

        final names = uniqueExercises
            .map((e) => (e['name'] ?? '').toString())
            .where((s) => s.trim().isNotEmpty)
            .toList();

        final Map<String, int> muscleCounts = {};
        final exerciseCountsByType = <String, int>{
          'Push': 0,
          'Pull': 0,
          'Legs': 0,
          'Core': 0,
        };

        for (final e in uniqueExercises) {
          final mg = (e['primary_muscle_group'] ?? '').toString();
          if (mg.isNotEmpty) {
            muscleCounts[mg] = (muscleCounts[mg] ?? 0) + 1;
          }

          final category = _workoutCategory(
            muscleGroup: mg,
            type: (e['type'] ?? '').toString(),
          );

          if (category != null) {
            exerciseCountsByType[category] =
                (exerciseCountsByType[category] ?? 0) + 1;
          }
        }

        final label = _dominantWorkoutType(
          exerciseCounts: exerciseCountsByType,
          volumeByType: volumeByDayByType[day] ?? const {},
        );

        final first = firstSessionLocalByDay[day];
        final last = lastSessionLocalByDay[day];
        final durationMin = _activeWorkoutMinutes(
          workoutTimesByDay[day] ?? const <DateTime>[],
        );

        ownSummaries.add(
          DayWorkoutSummary(
            day: day,
            userId: user.id,
            username: _username ?? '',
            isCurrentUser: true,
            exerciseNames: names,
            exerciseSetCountsByName: Map<String, int>.from(
              setCountsByDayByName[day] ?? const {},
            ),
            muscleGroupCounts: muscleCounts,
            dayTypeLabel: label,
            workoutDurationMinutes: durationMin,
            sortTime: last ?? first ?? day,
          ),
        );
      }

      final friendFeed =
          await _friendProfileService.loadAcceptedFriendWorkoutFeed();

      final friendSummaries = <DayWorkoutSummary>[];
      for (final friend in friendFeed) {
        friendSummaries.addAll(_buildFriendWorkoutSummaries(friend));
      }

      final merged = <DayWorkoutSummary>[
        ...ownSummaries,
        ...friendSummaries,
      ]..sort((a, b) => b.sortTime.compareTo(a.sortTime));

      if (!mounted) return;
      setState(() => workoutFeed = merged);
    } catch (e, st) {
      debugPrint('Error loading workout summary: $e');
      debugPrint('$st');
      if (!mounted) return;

      setState(() => workoutFeed = []);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Failed to load workouts: $e')));
    } finally {
      if (mounted) setState(() => isLoading = false);
    }
  }

  // ===================== Suggest routine UI =====================

  String _suggestedLabel(SuggestedDayType t) {
    switch (t) {
      case SuggestedDayType.push:
        return 'Push';
      case SuggestedDayType.pull:
        return 'Pull';
      case SuggestedDayType.legsCore:
        return 'Legs/Core';
      case SuggestedDayType.chest:
        return 'Chest';
      case SuggestedDayType.back:
        return 'Back';
      case SuggestedDayType.shoulders:
        return 'Shoulders';
      case SuggestedDayType.arms:
        return 'Arms';
      case SuggestedDayType.legs:
        return 'Legs';
      case SuggestedDayType.core:
        return 'Core';
    }
  }

  String _choiceLabel(SuggestedDayTypeChoice c) {
    switch (c) {
      case SuggestedDayTypeChoice.auto:
        return 'Auto (Rotate)';
      case SuggestedDayTypeChoice.push:
        return 'Push';
      case SuggestedDayTypeChoice.pull:
        return 'Pull';
      case SuggestedDayTypeChoice.legsCore:
        return 'Legs/Core';
      case SuggestedDayTypeChoice.chest:
        return 'Chest';
      case SuggestedDayTypeChoice.back:
        return 'Back';
      case SuggestedDayTypeChoice.shoulders:
        return 'Shoulders';
      case SuggestedDayTypeChoice.arms:
        return 'Arms';
      case SuggestedDayTypeChoice.legs:
        return 'Legs';
      case SuggestedDayTypeChoice.core:
        return 'Core';
    }
  }

  // Keep cardio independent of the strength service's ten-minute slots.
  Future<Map<String, dynamic>?> _pickCardio({String? excludeId}) async {
    final uid = supabase.auth.currentUser?.id;
    if (uid == null) return null;
    final profile = await supabase.from('profiles').select('active_gym_id')
        .eq('id', uid).maybeSingle();
    final gym = profile?['active_gym_id']?.toString() ?? '';
    if (gym.isEmpty) return null;

    final links = await supabase.from('equipment_gyms').select('equipment_id')
        .eq('user_id', uid).eq('gym_id', gym);
    final ids = links.map((row) => (row['equipment_id'] ?? '').toString().trim())
        .where((id) => id.isNotEmpty).toSet();
    if (ids.isEmpty) return null;
    final equipment = await supabase.from('equipment').select('id, name')
        .eq('user_id', uid).eq('kind', 'equipment').inFilter('id', ids.toList());
    final names = {for (final item in equipment) item['id'].toString(): item['name']};
    if (names.isEmpty) return null;
    final rows = await supabase.from('exercises')
        .select('id, name, type, primary_muscle_group, equipment_id, video_url, video_source_exercise_id')
        .eq('user_id', uid).eq('type', 'cardio')
        .inFilter('equipment_id', names.keys.toList());
    final options = rows.where((row) => row['id'] != excludeId).toList();
    if (options.isEmpty) return null;
    options.shuffle();
    final selected = options.first;
    return {...selected, 'equipment_name': names[selected['equipment_id']]};
  }

  Future<void> _changeCardio() async {
    if (_isSuggesting) return;
    setState(() => _isSuggesting = true);
    try {
      final next = await _pickCardio(excludeId: _cardioExercise?['id']?.toString());
      if (!mounted || _cardioMinutes == 0) return;
      if (next == null) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('No other cardio exercises available at this gym.'),
        ));
        return;
      }
      setState(() => _cardioExercise = next);
      await _persistSuggestedRoutineToPrefs();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not load cardio exercises. Try again.')),
        );
      }
    } finally {
      if (mounted) setState(() => _isSuggesting = false);
    }
  }

  Widget _cardioSection() {
    final ex = _cardioExercise;
    final equipment = (ex?['equipment_name'] ?? '').toString().trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(height: 24),
        Row(children: [
          Icon(Icons.favorite_border, color: Theme.of(context).colorScheme.primary),
          const SizedBox(width: 8),
          Expanded(child: Text('Cardio', style: Theme.of(context).textTheme.titleMedium)),
          Text('$_cardioMinutes min', style: const TextStyle(fontWeight: FontWeight.bold)),
        ]),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: IconButton(
            tooltip: ex == null ? 'Find cardio exercise' : 'Shuffle cardio',
            icon: Icon(ex == null ? Icons.refresh : Icons.shuffle, size: 18),
            onPressed: _isSuggesting ? null : _changeCardio,
          ),
          title: Text((ex?['name'] ?? 'Cardio of your choice').toString()),
          subtitle: ex == null
              ? const Text('Add a Cardio exercise at this gym, then tap refresh.')
              : equipment.isEmpty ? null : Text(equipment),
          trailing: ex == null ? null : const Text('Log'),
          onTap: ex == null ? null : () => _openExerciseSessionFromSuggestion(ex),
        ),
      ],
    );
  }

  Future<void> _openSuggestRoutineDialog() async {
    final form = GlobalKey<FormState>();
    var strength = _lastSuggestedMinutes.toString();
    var cardio = _cardioMinutes > 0 ? _cardioMinutes.toString() : '';
    var include = _cardioMinutes > 0;
    var choice = _defaultChoice;

    String? validateMinutes(String? value) =>
        (int.tryParse(value?.trim() ?? '') ?? 0) > 0
            ? null : 'Enter a positive whole number of minutes.';

    final res = await showDialog<_SuggestDialogResult>(
      context: context,
      builder: (_) => StatefulBuilder(builder: (dialog, update) {
        final mainMinutes = int.tryParse(strength.trim()) ?? 0;
        final extra = include ? int.tryParse(cardio.trim()) ?? 0 : 0;
        return AlertDialog(
          scrollable: true,
          title: const Text('Suggest Balanced Workout'),
          content: Form(
            key: form,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextFormField(
                  initialValue: strength,
                  keyboardType: TextInputType.number,
                  validator: validateMinutes,
                  onChanged: (v) => update(() => strength = v),
                  decoration: InputDecoration(
                    labelText: include ? 'Strength (minutes)' : 'Workout length (minutes)',
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<SuggestedDayTypeChoice>(
                  value: choice,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'Type',
                    border: OutlineInputBorder(),
                  ),
                  items: [
                    for (final c in SuggestedDayTypeChoice.values)
                      if (c != SuggestedDayTypeChoice.legsCore)
                        DropdownMenuItem(value: c, child: Text(_choiceLabel(c))),
                  ],
                  onChanged: (v) {
                    if (v != null) choice = v;
                  },
                ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: const Text('Include cardio'),
                  value: include,
                  onChanged: (v) => update(() => include = v ?? false),
                ),
                if (include) ...[
                  TextFormField(
                    initialValue: cardio,
                    keyboardType: TextInputType.number,
                    validator: validateMinutes,
                    onChanged: (v) => update(() => cardio = v),
                    decoration: const InputDecoration(
                      labelText: 'Cardio (minutes)',
                      hintText: 'e.g. 10',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  if (mainMinutes > 0 && extra > 0)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text('${mainMinutes + extra} min total'),
                    ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () {
                if (form.currentState?.validate() != true) return;
                Navigator.pop(dialog, _SuggestDialogResult(
                  minutes: mainMinutes, cardioMinutes: extra, choice: choice,
                ));
              },
              child: const Text('Suggest'),
            ),
          ],
        );
      }),
    );

    if (res == null || !mounted) return;
    _lastSuggestedMinutes = res.minutes;
    await _buildSuggestedRoutine(
      minutes: res.minutes,
      cardioMinutes: res.cardioMinutes,
      choice: res.choice,
      randomize: false,
    );
  }

  Future<void> _buildSuggestedRoutine({
    required int cardioMinutes,
    required int minutes,
    required SuggestedDayTypeChoice choice,
    required bool randomize,
  }) async {
    if (_isSuggesting) return;

    setState(() => _isSuggesting = true);

    try {
      final fixedType = randomize ? _suggestedRoutine?.dayType : null;

      final routine = await _suggestionService.buildRoutine(
        minutes: minutes,
        choice: choice,
        randomize: randomize,
        fixedDayTypeForRandomize: fixedType,
      );

      final enrichedRoutine =
          await _suggestionService.enrichRoutineVideoAvailability(routine);

      if (!mounted) return;
      Map<String, dynamic>? cardio;
      if (cardioMinutes > 0) {
        try {
          cardio = await _pickCardio();
        } catch (e) {
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Could not load cardio exercises. Tap refresh to retry.'),
          ));
        }
      }
      if (!mounted) return;
      _individualRandomizeHistoryBySlot.clear();
      setState(() {
        _suggestedRoutine = enrichedRoutine;
        _cardioMinutes = cardioMinutes;
        _cardioExercise = cardio;
      });
      await _refreshSuggestedExercisePositions();

      // ✅ Persist after any change
      await _persistSuggestedRoutineToPrefs();

      if (enrichedRoutine.exercises.isEmpty &&
          enrichedRoutine.message != null) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(enrichedRoutine.message!)));
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Failed to build suggestion: $e')));
    } finally {
      if (mounted) setState(() => _isSuggesting = false);
    }
  }


  Future<void> _randomizeSuggestedExerciseAt(int index) async {
    final current = _suggestedRoutine;
    if (current == null || _isSuggesting) return;
    if (index < 0 || index >= current.exercises.length) return;

    final currentExerciseId = (current.exercises[index]['id'] ?? '').toString();

    setState(() => _isSuggesting = true);

    try {
      final updatedRoutine = await _suggestionService.randomizeExerciseInRoutine(
        routine: current,
        index: index,
        individualRandomizeHistoryBySlot: _individualRandomizeHistoryBySlot,
      );

      final enrichedRoutine =
          await _suggestionService.enrichRoutineVideoAvailability(
        updatedRoutine,
      );

      if (!mounted) return;

      final updatedExerciseId = index < enrichedRoutine.exercises.length
          ? (enrichedRoutine.exercises[index]['id'] ?? '').toString()
          : currentExerciseId;

      if (updatedExerciseId == currentExerciseId) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No replacement exercise available for this muscle group.'),
          ),
        );
        return;
      }

      setState(() => _suggestedRoutine = enrichedRoutine);
      await _refreshSuggestedExercisePositions();

      await _persistSuggestedRoutineToPrefs();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to randomize exercise: $e')),
      );
    } finally {
      if (mounted) setState(() => _isSuggesting = false);
    }
  }


  Future<void> _confirmAndClearSuggestedRoutine() async {
    final hasRoutine = _suggestedRoutine != null;
    if (!hasRoutine) return;

    final confirm = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Remove suggested routine?'),
        content: const Text(
          'This will clear your current suggested routine. You can always generate another later.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );

    if (confirm != true) return;

    if (!mounted) return;
    setState(() {
      _suggestedRoutine = null;
      _cardioMinutes = 0;
      _cardioExercise = null;
      _lastCompletedPositionByExercise.clear();
    });
    ++_positionLookupGeneration;
    await _clearSuggestedRoutinePersisted();
  }

  Future<bool> _handleBackPressedWithWarning() async {
    // If there's an active suggested routine, warn once per app session.
    if (_suggestedRoutine != null && !_didShowCloseWarningThisSession) {
      _didShowCloseWarningThisSession = true;

      await showDialog<void>(
        context: context,
        builder: (_) => AlertDialog(
          title: const Text('Careful—don’t lose your routine'),
          content: const Text(
            'If you close the app mid-workout, your suggested routine might not be shown again unless it’s saved. '
            'Good news: Fit Quest now saves your current suggestion automatically.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Got it'),
            ),
          ],
        ),
      );

      // Persist just in case.
      await _persistSuggestedRoutineToPrefs();
    }

    return true; // allow pop
  }

  Widget _buildSuggestedRoutineCard() {
    final s = _suggestedRoutine;
    if (s == null) return const SizedBox.shrink();

    final title = _suggestedLabel(s.dayType);
    final exCount = s.exercises.length;

    return Card(
      elevation: 0,
      color: FitQuestTheme.surface,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Text('☯', style: TextStyle(fontSize: 26)),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Suggested Routine',
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Clear',
                  onPressed: _isSuggesting ? null : _confirmAndClearSuggestedRoutine,
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    border: Border.all(color: Theme.of(context).dividerColor),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Text(
                    title,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _cardioMinutes > 0
                        ? '${s.minutes + _cardioMinutes} min total'
                        : '${s.minutes} min • $exCount exercise${exCount == 1 ? '' : 's'}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            if (_cardioMinutes > 0)
              Text('Strength • ${s.minutes} min • $exCount exercise${exCount == 1 ? '' : 's'}',
                  style: Theme.of(context).textTheme.titleSmall),
            if (s.exercises.isEmpty)
              Text(s.message ?? 'No suggestions available.')
            else
              ...s.exercises.asMap().entries.map((entry) {
                final index = entry.key;
                final ex = entry.value;
                final name = (ex['name'] ?? '').toString();
                final lastPosition = _lastCompletedPositionByExercise[
                    (ex['id'] ?? '').toString().trim()];
                final mg = (ex['primary_muscle_group'] ?? '').toString();
                final equipmentName = (ex['equipment_name'] ?? '')
                    .toString()
                    .trim();
                final hasTrainerVideo =
                    ex['has_trainer_video'] == true;
                final hasUserVideo = ex['has_user_video'] == true;

                return InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: () => _openExerciseSessionFromSuggestion(ex),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: 8,
                      horizontal: 6,
                    ),
                    child: Row(
                      children: [
                        IconButton(
                          tooltip: 'Randomize this exercise',
                          onPressed: _isSuggesting
                              ? null
                              : () => _randomizeSuggestedExerciseAt(index),
                          icon: const Icon(Icons.shuffle, size: 18),
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 32,
                            minHeight: 32,
                          ),
                          visualDensity: VisualDensity.compact,
                        ),
                        const SizedBox(width: 4),
                        if (hasTrainerVideo) ...[
                          const Tooltip(
                            message: 'Trainer form video available',
                            child: Icon(
                              Icons.play_circle_fill_rounded,
                              size: 19,
                            ),
                          ),
                          const SizedBox(width: 8),
                        ],
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                equipmentName.isEmpty
                                    ? '$name ($mg)'
                                    : '$name ($mg)  •  $equipmentName',
                                style: const TextStyle(fontWeight: FontWeight.w600),
                              ),
                              if (lastPosition != null) ...[
                                const SizedBox(height: 3),
                                Text(
                                  'Last completed as ${MuscleExercisePositionService.label(lastPosition, mg)}',
                                  style: Theme.of(context).textTheme.bodySmall,
                                ),
                              ],
                            ],
                          ),
                        ),
                        if (hasUserVideo) ...[
                          const Tooltip(
                            message: 'Your form video uploaded',
                            child: Icon(
                              Icons.person_pin_circle_rounded,
                              size: 20,
                            ),
                          ),
                          const SizedBox(width: 8),
                        ],
                        Text(
                          'Log',
                          style: TextStyle(
                            fontWeight: FontWeight.w700,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              }),
            if (_cardioMinutes > 0) _cardioSection(),
          ],
        ),
      ),
    );
  }

  Widget _buildWorkoutFilterBar() {
    return Row(
      children: WorkoutFilter.values.map((filter) {
        final selected = _selectedFilter == filter;

        return Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: OutlinedButton(
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 10),
                backgroundColor: selected
                    ? Theme.of(context)
                        .colorScheme
                        .primary
                        .withValues(alpha: 0.15)
                    : null,
                side: BorderSide(
                  color: selected
                      ? Theme.of(context).colorScheme.primary
                      : Theme.of(context).dividerColor,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              onPressed: () {
                setState(() => _selectedFilter = filter);
              },
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  _filterLabel(filter),
                  style: TextStyle(
                    fontWeight:
                        selected ? FontWeight.bold : FontWeight.w600,
                    color: selected
                        ? const Color(0xFFD4C2FF)
                        : const Color(0xFFF4F6FB),
                  ),
                ),
              ),
            ),
          ),
        );
      }).toList(),
    );
  }

  Widget _buildFriendsToggle() {
    return Row(
      children: [
        const Icon(Icons.people_outline, size: 20),
        const SizedBox(width: 8),
        const Expanded(
          child: Text(
            'Show friends in workout summary feed',
            style: TextStyle(color: Color(0xFFF4F6FB), fontWeight: FontWeight.w700),
          ),
        ),
        Switch(
          value: _showFriends,
          onChanged: (value) {
            setState(() => _showFriends = value);
          },
        ),
      ],
    );
  }

  Widget _homeActionRow({
    required String label,
    required String tooltip,
    required Widget icon,
    required VoidCallback? onPressed,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: FitQuestTheme.surface,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onPressed,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 6),
            decoration: BoxDecoration(
              border: Border.all(color: FitQuestTheme.outline),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    label,
                    style: const TextStyle(
                      color: Color(0xFFF4F6FB),
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: tooltip,
                  onPressed: onPressed,
                  color: FitQuestTheme.accent,
                  icon: icon,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ===================== UI =====================

  @override
  Widget build(BuildContext context) {
    if (isLoading) {
      return Theme(
        data: FitQuestTheme.dark,
        child: const ColoredBox(
          color: FitQuestTheme.background,
          child: Center(child: CircularProgressIndicator()),
        ),
      );
    }

    final entries = _workoutEntries();

    // ✅ BEFORE-pop handling: prevent pop, show warning once, then pop manually.
    return Theme(
      data: FitQuestTheme.dark,
      child: ColoredBox(
        color: FitQuestTheme.background,
        child: PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;

        final allow = await _handleBackPressedWithWarning();
        if (!mounted) return;

        if (allow) {
          Navigator.of(context).pop(result);
        }
      },
      child: Column(
        children: [
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
              child: ListView(
          children: [
            // Home actions: descriptive labels on the left, buttons on the right.
            Column(
              children: [
                _homeActionRow(
                  label: 'Track/Share Calories',
                  tooltip: 'Track/Share Calories',
                  icon: const Icon(Icons.restaurant),
                  onPressed: _openMealTracker,
                ),
                _homeActionRow(
                  label: 'Suggest Balanced Workout',
                  tooltip: 'Suggest Balanced Workout',
                  icon: _isSuggesting
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('☯', style: TextStyle(fontSize: 26)),
                  onPressed: _isSuggesting ? null : _openSuggestRoutineDialog,
                ),
                _homeActionRow(
                  label: _workoutDateService.isBacklogging
                      ? 'Change Backlog Date'
                      : 'Backlog Workout',
                  tooltip: 'Choose a past workout date',
                  icon: const Icon(Icons.history),
                  onPressed: _startBacklogWorkout,
                ),
                _homeActionRow(
                  label: 'Report Bug / Suggest Feature',
                  tooltip: 'Report a bug or suggest a feature',
                  icon: const Icon(Icons.bug_report_outlined),
                  onPressed: _isSubmittingReport ? null : _openReportDialog,
                ),
                _homeActionRow(
                  label: 'Share Completed Workout',
                  tooltip: 'Share Completed Workout',
                  icon: const Icon(Icons.share),
                  onPressed: entries.any((s) => s.isCurrentUser)
                      ? _openSharePicker
                      : null,
                ),
              ],
            ),
            const SizedBox(height: 12),
            _buildBacklogStatus(),
            if (_workoutDateService.isBacklogging) const SizedBox(height: 12),
            _buildSuggestedRoutineCard(),
            if (_suggestedRoutine != null) const SizedBox(height: 12),

            Text(
              'Workout Summary Feed',
              style: const TextStyle(color: Color(0xFFF4F6FB), fontSize: 24, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 12),

            _buildWorkoutFilterBar(),
            const SizedBox(height: 10),
            _buildFriendsToggle(),
            const SizedBox(height: 12),

            if (workoutFeed.isEmpty)
              const Text('No workouts logged yet.')
            else if (entries.isEmpty)
              const Text('No workouts match the current filters.')
            else
              ...entries.map((s) {
                final date = s.day;

                final muscleEntries = s.muscleGroupCounts.entries.toList()
                  ..sort((a, b) => b.value.compareTo(a.value));

                return Container(
                  margin: const EdgeInsets.only(bottom: 10),
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: FitQuestTheme.surface,
                    border: Border.all(color: FitQuestTheme.outline),
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Row(
                              children: [
                                Text(
                                  _formatDate(date),
                                  style: const TextStyle(
                                    color: Color(0xFFF4F6FB),
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  '${s.workoutDurationMinutes} min',
                                  style: Theme.of(context).textTheme.bodySmall,
                                ),
                              ],
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: s.isCurrentUser
                                ? Text(
                                    s.displayOwner,
                                    style: Theme.of(context)
                                        .textTheme
                                        .bodySmall
                                        ?.copyWith(
                                          fontWeight: FontWeight.w700,
                                        ),
                                  )
                                : InkWell(
                                    onTap: () => _openFriendProfile(s),
                                    borderRadius: BorderRadius.circular(6),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 4,
                                        vertical: 4,
                                      ),
                                      child: Text(
                                        s.displayOwner,
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodySmall
                                            ?.copyWith(
                                              fontWeight: FontWeight.w700,
                                              color: const Color(0xFF78E4C4),
                                              decoration:
                                                  TextDecoration.underline,
                                              decorationColor:
                                                  const Color(0xFF78E4C4),
                                            ),
                                      ),
                                    ),
                                  ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              border: Border.all(
                                color: Theme.of(context).dividerColor,
                              ),
                              borderRadius: BorderRadius.circular(16),
                            ),
                            child: Text(
                              s.dayTypeLabel,
                              style: const TextStyle(
                                color: Color(0xFFF4F6FB),
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      if (muscleEntries.isNotEmpty)
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: muscleEntries.map((e) {
                            return Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 6,
                              ),
                              decoration: BoxDecoration(
                                color: FitQuestTheme.raisedSurface,
                                border: Border.all(color: FitQuestTheme.outline),
                                borderRadius: BorderRadius.circular(16),
                              ),
                              child: Text('${e.key}: ${e.value}', style: const TextStyle(color: Color(0xFFF4F6FB), fontWeight: FontWeight.w700)),
                            );
                          }).toList(),
                        ),
                      const SizedBox(height: 8),
                      ...s.exerciseNames.map((name) {
                        final sets = s.exerciseSetCountsByName[name] ?? 0;
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Text('• $name ${sets}x', style: const TextStyle(color: Color(0xFFE4E9F2))),
                        );
                      }),
                      const Divider(height: 24),
                    ],
                  ),
                );
              }).toList(),
          ],
              ),
            ),
          ),
        ],
      ),
        ),
      ),
    );
  }
}

class _SuggestDialogResult {
  final int minutes;
  final SuggestedDayTypeChoice choice;

  final int cardioMinutes;

  _SuggestDialogResult({
    required this.minutes,
    required this.choice,
    required this.cardioMinutes,
  });
}
