import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';

import '../models/radio_station.dart';
import 'app_state.dart';
import 'artwork_palette_service.dart';
import 'audio_controller.dart';
import 'local_cache_service.dart';

class RadioController extends ChangeNotifier {
  RadioController._() {
    final p = AudioController.instance.player;
    p.playerStateStream.listen((state) {
      if (state.playing) {
        _disarmWatchdog();
        if (_currentStation != null) {
          verifiedStationIds.add(_currentStation!.id);
          unhealthyStationIds.remove(_currentStation!.id);
        }
        if (_isLoading) {
          _isLoading = false;
          _errorMessage = null;
        }
      }
      if (state.processingState == ProcessingState.completed) {
        _disarmWatchdog();
        nextStation();
      }
      notifyListeners();
    });

    p.currentIndexStream.listen((idx) {
      if (_currentStation != null &&
          idx != null &&
          idx >= 0 &&
          idx < _stationQueue.length) {
        final target = _stationQueue[idx];
        if (_currentStation?.id != target.id) {
          _currentStation = target;
          _isLoading = false;
          _errorMessage = null;
          _disarmWatchdog();
          notifyListeners();
        }
      }
    });

    p.playbackEventStream.listen(
      (_) {},
      onError: (Object e, StackTrace st) {
        if (_currentStation != null && !_isConnecting) {
          debugPrint('[RadioController] Playback error: $e');
          _handleStreamError();
        }
      },
    );
  }
  static final RadioController instance = RadioController._();

  List<RadioStation> _stationQueue = RadioStation.stations;
  List<RadioStation> get stationQueue => _stationQueue;

  RadioStation? _currentStation;
  RadioStation? get currentStation => _currentStation;

  bool _isLoading = false;
  bool get isLoading => _isLoading;

  String? _errorMessage;
  String? get errorMessage => _errorMessage;

  bool _isHandlingError = false;
  bool _isConnecting = false;
  bool _hasLoadedRadioSource = false;
  int _currentIndex = 0;

  final Map<String, String> _resolvedStreamUrls = {};
  final Set<String> verifiedStationIds = {};
  final Set<String> unhealthyStationIds = {};
  final Map<String, int> _stationScores = {};
  bool _isCheckingHealth = false;
  DateTime? _lastHealthCheck;

  int getStationScore(String id) => _stationScores[id] ?? 0;

  Future<void> _loadScores() async {
    final cached = await LocalCacheService.instance.get<Map<String, int>>(
      'radio_station_scores_v1',
      maxAge: const Duration(days: 7),
      fromJson: (raw) => (raw as Map).map((k, v) => MapEntry(k.toString(), (v as num).toInt())),
    );
    if (cached != null) {
      _stationScores.addAll(cached);
      for (final e in cached.entries) {
        if (e.value > 0) verifiedStationIds.add(e.key);
        if (e.value < 0) unhealthyStationIds.add(e.key);
      }
      notifyListeners();
    }
  }

  Future<void> _saveScores() async {
    await LocalCacheService.instance.set(
      'radio_station_scores_v1',
      _stationScores,
      ttl: const Duration(days: 7),
    );
  }

  /// Automatically probes stations in the background and ranks fast/live stations at the top.
  Future<void> runBackgroundHealthCheck({bool force = false}) async {
    if (_isCheckingHealth) return;
    if (!force &&
        _lastHealthCheck != null &&
        DateTime.now().difference(_lastHealthCheck!).inMinutes < 15) {
      return;
    }
    _isCheckingHealth = true;
    await _loadScores();

    final stations = RadioStation.allStations;
    final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 2500);

    try {
      const batchSize = 10;
      for (int i = 0; i < stations.length; i += batchSize) {
        final batch = stations.sublist(i, (i + batchSize).clamp(0, stations.length));
        await Future.wait(batch.map((s) async {
          final sw = Stopwatch()..start();
          try {
            final req = await client.getUrl(Uri.parse(s.effectiveStreamUrl));
            req.followRedirects = true;
            req.headers.set('User-Agent', 'Mozilla/5.0');
            final res = await req.close().timeout(const Duration(milliseconds: 2500));
            await res.drain<void>();
            sw.stop();
            if (res.statusCode >= 200 && res.statusCode < 300) {
              final bonus = sw.elapsedMilliseconds < 1000 ? 120 : 80;
              _stationScores[s.id] = bonus;
              verifiedStationIds.add(s.id);
              unhealthyStationIds.remove(s.id);
            } else {
              _stationScores[s.id] = -100;
              unhealthyStationIds.add(s.id);
              verifiedStationIds.remove(s.id);
            }
          } catch (_) {
            _stationScores[s.id] = -100;
            unhealthyStationIds.add(s.id);
            verifiedStationIds.remove(s.id);
          }
        }));
        notifyListeners();
      }
      _lastHealthCheck = DateTime.now();
      await _saveScores();
    } finally {
      client.close(force: true);
      _isCheckingHealth = false;
    }
  }

  bool isStationPlaying(String id) {
    final p = AudioController.instance.player;
    return _currentStation?.id == id && p.playing;
  }

  bool isStationActive(String id) {
    return _currentStation?.id == id;
  }

  Timer? _watchdogTimer;

  void _armWatchdog(String stationId) {
    _watchdogTimer?.cancel();
    _watchdogTimer = Timer(const Duration(seconds: 12), () {
      final p = AudioController.instance.player;
      if (_currentStation?.id == stationId && (_isLoading || p.processingState == ProcessingState.buffering || p.processingState == ProcessingState.loading)) {
        if (!p.playing) {
          _isLoading = false;
          _errorMessage = 'Station stream is slow or unavailable. Tap to retry.';
          notifyListeners();
        }
      }
    });
  }

  void _disarmWatchdog() {
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
  }

  void clear() {
    _disarmWatchdog();
    _hasLoadedRadioSource = false;
    _currentStation = null;
    _isLoading = false;
    _errorMessage = null;
    notifyListeners();
  }

  Future<void> _handleStreamError() async {
    if (_isHandlingError || _currentStation == null) return;
    _isHandlingError = true;
    try {
      final st = _currentStation!;
      final freshUrl = await _resolveOnlineRadioFmStream(st.id);
      if (freshUrl != null && freshUrl.isNotEmpty && _currentStation?.id == st.id) {
        final p = AudioController.instance.player;
        await p.setAudioSource(_buildStationAudioSource(st, overrideUrl: freshUrl));
        await p.setLoopMode(LoopMode.off);
        p.play();
        _errorMessage = null;
        _isLoading = false;
        notifyListeners();
        return;
      }
      _isLoading = false;
      _errorMessage = 'Could not connect to live stream';
      notifyListeners();
    } catch (_) {
      _isLoading = false;
      _errorMessage = 'Could not connect to live stream';
      notifyListeners();
    } finally {
      _isHandlingError = false;
    }
  }

  Future<void> toggleStation(RadioStation station, {List<RadioStation>? customQueue}) async {
    final p = AudioController.instance.player;
    if (_currentStation?.id == station.id && _hasLoadedRadioSource) {
      if (_errorMessage != null) {
        await playStation(station, customQueue: customQueue);
        return;
      }
      if (p.playing) {
        await p.pause();
      } else {
        await p.play();
      }
      notifyListeners();
      return;
    }

    await playStation(station, customQueue: customQueue);
  }

  Future<String?> _resolveOnlineRadioFmStream(String stationId) async {
    if (_resolvedStreamUrls.containsKey(stationId)) {
      return _resolvedStreamUrls[stationId];
    }
    try {
      final res = await http.get(
        Uri.parse('https://onlineradiofm.in/stations/$stationId'),
        headers: {'User-Agent': 'Mozilla/5.0 (Linux; Android 10)'},
      ).timeout(const Duration(seconds: 5));
      if (res.statusCode == 200) {
        final m = RegExp(r'var\s+FILE\s*=\s*["\x27]([^"\x27]+)["\x27]').firstMatch(res.body);
        if (m != null) {
          final url = m.group(1);
          if (url != null && url.startsWith('http')) {
            _resolvedStreamUrls[stationId] = url;
            return url;
          }
        }
      }
    } catch (_) {}
    return null;
  }

  Future<String> _resolveRedirects(String url) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      var current = Uri.parse(url);
      for (int i = 0; i < 4; i++) {
        final req = await client.getUrl(current);
        req.followRedirects = false;
        req.headers.set('User-Agent',
            'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36');
        final res = await req.close().timeout(const Duration(seconds: 4));
        if (res.isRedirect || (res.statusCode >= 300 && res.statusCode < 400)) {
          final loc = res.headers.value(HttpHeaders.locationHeader);
          await res.listen((_) {}).cancel();
          if (loc != null && loc.isNotEmpty) {
            current = current.resolve(loc);
            continue;
          }
        } else {
          // Do NOT drain() an infinite live audio stream — cancel immediately!
          await res.listen((_) {}).cancel();
        }
        break;
      }
      return current.toString();
    } catch (_) {
      return url;
    } finally {
      client.close(force: true);
    }
  }

  AudioSource _buildStationAudioSource(RadioStation station, {String? overrideUrl}) {
    final url = overrideUrl ?? station.effectiveStreamUrl;
    return AudioSource.uri(
      Uri.parse(url),
      headers: const {
        'User-Agent':
            'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36',
      },
      tag: MediaItem(
        id: station.id,
        title: station.name,
        album: '🔴 Live Radio Stream',
        artist: '🔴 Live Radio Stream • ${station.frequency}',
        artUri: station.imageUrl != null ? Uri.tryParse(station.imageUrl!) : null,
      ),
    );
  }

  Future<void> playStation(RadioStation station, {List<RadioStation>? customQueue}) async {
    _disarmWatchdog();
    _isConnecting = true;
    AudioController.instance.ensureNotificationPermission();
    _currentStation = station;
    _isLoading = true;
    _errorMessage = null;
    _armWatchdog(station.id);

    if (station.imageUrl != null && station.imageUrl!.isNotEmpty) {
      ArtworkPaletteService.instance.extractAndApply(
        imageUrl: station.imageUrl,
        cacheKey: 'radio_${station.id}',
      );
    } else {
      AppState.instance.setDynamicAccentColor(station.color);
    }
    notifyListeners();

    final p = AudioController.instance.player;

    // Clear music queues & cancel any pending episode prefetch to prevent conflict
    AudioController.instance.clearMusicQueues();

    _stationQueue = (customQueue != null && customQueue.isNotEmpty)
        ? customQueue
        : RadioStation.allStations;

    final targetIdx = _stationQueue.indexWhere((s) => s.id == station.id);
    _currentIndex = targetIdx >= 0 ? targetIdx : 0;

    final candidates = <String>[
      station.effectiveStreamUrl,
      if (station.fallbackStreamUrl != null &&
          station.fallbackStreamUrl!.trim().isNotEmpty &&
          station.fallbackStreamUrl!.trim() != station.effectiveStreamUrl)
        station.fallbackStreamUrl!.trim(),
    ];

    try {
      await p.stop();
    } catch (_) {}

    await p.setVolume(1.0);
    await p.setLoopMode(LoopMode.off);
    await p.setShuffleModeEnabled(false);

    try {
      for (final rawUrl in candidates) {
        if (_currentStation?.id != station.id) return;
        try {
          final url = await _resolveRedirects(rawUrl);
          if (_currentStation?.id != station.id) return;
          await p.setAudioSource(_buildStationAudioSource(station, overrideUrl: url));
          _hasLoadedRadioSource = true;
          unawaited(p.play());
          _isLoading = false;
          _errorMessage = null;
          notifyListeners();
          return;
        } catch (e) {
          debugPrint('[RadioController] Primary/fallback stream failed ($rawUrl): $e');
        }
      }

      // Final fallback: dynamically resolve fresh live stream URL from embed page
      if (_currentStation?.id != station.id) return;
      final resolvedUrl = await _resolveOnlineRadioFmStream(station.id);
      if (resolvedUrl != null && resolvedUrl.isNotEmpty && _currentStation?.id == station.id) {
        try {
          await p.setAudioSource(_buildStationAudioSource(station, overrideUrl: resolvedUrl));
          _hasLoadedRadioSource = true;
          unawaited(p.play());
          _isLoading = false;
          _errorMessage = null;
          notifyListeners();
          return;
        } catch (e) {
          debugPrint('[RadioController] Resolved stream failed ($resolvedUrl): $e');
        }
      }

      if (_currentStation?.id == station.id) {
        unhealthyStationIds.add(station.id);
        _isLoading = false;
        _errorMessage = 'Station offline • Try another station';
        notifyListeners();
      }
    } finally {
      _isConnecting = false;
    }
  }

  Future<void> nextStation() async {
    if (_stationQueue.isEmpty) return;
    final nextIdx = (_currentIndex + 1) % _stationQueue.length;
    await playStation(_stationQueue[nextIdx]);
  }

  Future<void> previousStation() async {
    if (_stationQueue.isEmpty) return;
    final prevIdx = (_currentIndex - 1 + _stationQueue.length) % _stationQueue.length;
    await playStation(_stationQueue[prevIdx]);
  }

  Future<void> stop() async {
    final p = AudioController.instance.player;
    await p.stop();
    _currentStation = null;
    notifyListeners();
  }
}
