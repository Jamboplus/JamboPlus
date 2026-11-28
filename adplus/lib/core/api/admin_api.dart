import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/admin_api_config.dart';
import '../../models/admin_models.dart';

const _tokenKey = 'jamboad_admin_token_v2';
const _expiryKey = 'jamboad_admin_expires_at_v1';

/// Admin sessions last exactly this long from login (the server enforces it too).
const adminSessionDuration = Duration(hours: 24);

const _defaultAdminEmail = 'jamboplus@gmail.com';

class AdminApi {
  AdminApi()
      : _dio = Dio(
          BaseOptions(
            baseUrl: AdminApiConfig.baseUrl,
            connectTimeout: const Duration(seconds: 12),
            receiveTimeout: const Duration(seconds: 15),
            headers: {'Accept': 'application/json'},
          ),
        ) {
    // ignore: avoid_print
    print('JamboAd API → ${AdminApiConfig.baseUrl}');
  }

  final Dio _dio;
  String? _token;
  DateTime? _expiresAt;
  String? adminEmail;

  /// Called when the server rejects the saved session (expired / invalid).
  void Function()? onSessionExpired;

  String get baseUrl => AdminApiConfig.baseUrl;
  String? get token => _token;
  DateTime? get expiresAt => _expiresAt;

  /// True once the 24 hour session has run out.
  bool get isExpired => _expiresAt != null && !DateTime.now().isBefore(_expiresAt!);
  bool get isAuthenticated => _token != null && _token!.isNotEmpty && !isExpired;

  /// Restores the saved session. Returns true when a saved session existed but was
  /// discarded because its 24 hours were up.
  Future<bool> loadToken() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _token = prefs.getString(_tokenKey);
      final storedExpiry = prefs.getString(_expiryKey);
      _expiresAt =
          (storedExpiry != null ? DateTime.tryParse(storedExpiry)?.toLocal() : null) ??
              _tokenExpiry(_token);
      // Drop legacy tokens from older local/dev servers
      await prefs.remove('jamboad_admin_token');
    } catch (_) {
      _token = null;
      _expiresAt = null;
    }
    // A saved session older than 24 hours (or with no readable expiry) is never reused.
    if (_token != null && (_expiresAt == null || isExpired)) {
      await clearToken();
      return true;
    }
    return false;
  }

  /// Reads `exp` from the JWT so the expiry is known even if it was not stored.
  static DateTime? _tokenExpiry(String? token) {
    if (token == null) return null;
    final parts = token.split('.');
    if (parts.length != 3) return null;
    try {
      final payload = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
      );
      final exp = payload is Map ? payload['exp'] : null;
      if (exp is num) {
        return DateTime.fromMillisecondsSinceEpoch(exp.toInt() * 1000);
      }
    } catch (_) {}
    return null;
  }

  Future<void> saveToken(String token, {DateTime? expiresAt}) async {
    _token = token;
    _expiresAt =
        expiresAt ?? _tokenExpiry(token) ?? DateTime.now().add(adminSessionDuration);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_tokenKey, token);
      await prefs.setString(_expiryKey, _expiresAt!.toUtc().toIso8601String());
    } catch (_) {}
  }

  Future<void> clearToken() async {
    _token = null;
    _expiresAt = null;
    adminEmail = null;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_tokenKey);
      await prefs.remove(_expiryKey);
      await prefs.remove('jamboad_admin_token');
    } catch (_) {}
  }

  Options get _auth => Options(
        headers: _token != null ? {'Authorization': 'Bearer $_token'} : null,
      );

  Never _throw(DioException e) {
    final status = e.response?.statusCode;
    final data = e.response?.data;

    if (status == 401) {
      final serverMsg =
          data is Map ? data['error']?.toString().toLowerCase() ?? '' : '';
      if (serverMsg.contains('credential')) {
        throw ApiException('Nenosiri si sahihi', statusCode: 401);
      }
      // The saved session was rejected (24h limit reached or token invalid).
      onSessionExpired?.call();
      throw ApiException('Session imeisha. Ingia tena.', statusCode: 401);
    }

    if (data is Map && data['error'] != null) {
      throw ApiException(data['error'].toString(), statusCode: status);
    }

    if (e.type == DioExceptionType.connectionError ||
        e.type == DioExceptionType.connectionTimeout ||
        e.type == DioExceptionType.receiveTimeout ||
        e.type == DioExceptionType.sendTimeout) {
      throw ApiException(
        'Haijaweza kuunganishwa na server. Jaribu tena.',
        statusCode: null,
      );
    }

    throw ApiException('Hitilafu ya mtandao', statusCode: status);
  }

  Future<T> _wrap<T>(Future<T> Function() fn) async {
    try {
      return await fn();
    } on DioException catch (e) {
      _throw(e);
    }
  }

  /// Password-only login. The server picks the admin that owns the password.
  Future<Map<String, dynamic>> login(String password) async {
    return _wrap(() async {
      Response<Map<String, dynamic>> res;
      try {
        res = await _dio.post<Map<String, dynamic>>(
          '/v1/admin/login',
          data: {'password': password},
        );
      } on DioException catch (e) {
        // Servers that have not been updated yet still want an email too.
        final msg = e.response?.data is Map
            ? (e.response!.data as Map)['error']?.toString().toLowerCase() ?? ''
            : '';
        if (e.response?.statusCode == 400 && msg.contains('email')) {
          res = await _dio.post<Map<String, dynamic>>(
            '/v1/admin/login',
            data: {'email': _defaultAdminEmail, 'password': password},
          );
        } else {
          rethrow;
        }
      }
      final data = res.data!;
      await saveToken(
        data['token'] as String,
        expiresAt: DateTime.tryParse(data['expiresAt'] as String? ?? '')?.toLocal(),
      );
      final admin = data['admin'] as Map<String, dynamic>?;
      adminEmail = admin?['email'] as String?;
      return data;
    });
  }

  Future<Map<String, dynamic>> dashboard() async {
    return _wrap(() async {
      final res = await _dio.get<Map<String, dynamic>>(
        '/v1/admin/dashboard',
        options: _auth,
      );
      return res.data!;
    });
  }

  Future<List<dynamic>> listUsers() async {
    return _wrap(() async {
      final res = await _dio.get<List<dynamic>>('/v1/admin/users', options: _auth);
      return res.data ?? [];
    });
  }

  Future<Map<String, dynamic>> createUser(Map<String, dynamic> body) async {
    return _wrap(() async {
      final res = await _dio.post<Map<String, dynamic>>(
        '/v1/admin/users',
        data: body,
        options: _auth,
      );
      return res.data!;
    });
  }

  Future<Map<String, dynamic>> updateUser(String id, Map<String, dynamic> body) async {
    return _wrap(() async {
      final res = await _dio.put<Map<String, dynamic>>(
        '/v1/admin/users/$id',
        data: body,
        options: _auth,
      );
      return res.data!;
    });
  }

  /// Grant or revoke premium by userId, phone, or unique deviceId.
  Future<Map<String, dynamic>> setUserPremium(Map<String, dynamic> body) async {
    return _wrap(() async {
      final res = await _dio.post<Map<String, dynamic>>(
        '/v1/admin/users/premium',
        data: body,
        options: _auth,
      );
      return res.data!;
    });
  }

  /// Path-based grant/revoke (reliable when body lookup routes are missing).
  Future<Map<String, dynamic>> setUserAccess(
    String userId,
    Map<String, dynamic> body,
  ) async {
    return _wrap(() async {
      final res = await _dio.post<Map<String, dynamic>>(
        '/v1/admin/users/$userId/access',
        data: body,
        options: _auth,
      );
      return res.data!;
    });
  }

  Future<void> deleteUser(String id) async {
    return _wrap(() async {
      await _dio.delete('/v1/admin/users/$id', options: _auth);
    });
  }

  Future<int> deleteAllUsers() async {
    return _wrap(() async {
      final res = await _dio.delete<Map<String, dynamic>>(
        '/v1/admin/users',
        options: _auth,
      );
      return (res.data?['deleted'] as num?)?.toInt() ?? 0;
    });
  }

  Future<List<dynamic>> listChannels() async {
    return _wrap(() async {
      final res = await _dio.get<List<dynamic>>('/v1/admin/channels', options: _auth);
      return res.data ?? [];
    });
  }

  Future<Map<String, dynamic>> createChannel(Map<String, dynamic> body) async {
    return _wrap(() async {
      final res = await _dio.post<Map<String, dynamic>>(
        '/v1/admin/channels',
        data: body,
        options: _auth,
      );
      return res.data!;
    });
  }

  Future<Map<String, dynamic>> updateChannel(String id, Map<String, dynamic> body) async {
    return _wrap(() async {
      final res = await _dio.put<Map<String, dynamic>>(
        '/v1/admin/channels/$id',
        data: body,
        options: _auth,
      );
      return res.data!;
    });
  }

  Future<void> deleteChannel(String id) async {
    return _wrap(() async {
      await _dio.delete('/v1/admin/channels/$id', options: _auth);
    });
  }

  Future<List<dynamic>> listCarousel() async {
    return _wrap(() async {
      final res = await _dio.get<List<dynamic>>('/v1/admin/carousel', options: _auth);
      return res.data ?? [];
    });
  }

  Future<Map<String, dynamic>> createCarousel(Map<String, dynamic> body) async {
    return _wrap(() async {
      final res = await _dio.post<Map<String, dynamic>>(
        '/v1/admin/carousel',
        data: body,
        options: _auth,
      );
      return res.data!;
    });
  }

  Future<Map<String, dynamic>> updateCarousel(String id, Map<String, dynamic> body) async {
    return _wrap(() async {
      final res = await _dio.put<Map<String, dynamic>>(
        '/v1/admin/carousel/$id',
        data: body,
        options: _auth,
      );
      return res.data!;
    });
  }

  Future<void> deleteCarousel(String id) async {
    return _wrap(() async {
      await _dio.delete('/v1/admin/carousel/$id', options: _auth);
    });
  }

  Future<List<dynamic>> listPricing() async {
    return _wrap(() async {
      final res = await _dio.get<List<dynamic>>('/v1/admin/pricing', options: _auth);
      return res.data ?? [];
    });
  }

  Future<Map<String, dynamic>> createPricing(Map<String, dynamic> body) async {
    return _wrap(() async {
      final res = await _dio.post<Map<String, dynamic>>(
        '/v1/admin/pricing',
        data: body,
        options: _auth,
      );
      return res.data!;
    });
  }

  Future<Map<String, dynamic>> updatePricing(String id, Map<String, dynamic> body) async {
    return _wrap(() async {
      final res = await _dio.put<Map<String, dynamic>>(
        '/v1/admin/pricing/$id',
        data: body,
        options: _auth,
      );
      return res.data!;
    });
  }

  Future<void> deletePricing(String id) async {
    return _wrap(() async {
      await _dio.delete('/v1/admin/pricing/$id', options: _auth);
    });
  }

  Future<Map<String, dynamic>> getAppConfig() async {
    return _wrap(() async {
      final res = await _dio.get<Map<String, dynamic>>(
        '/v1/admin/app-config',
        options: _auth,
      );
      return res.data!;
    });
  }

  Future<Map<String, dynamic>> updateAppConfig(Map<String, dynamic> body) async {
    return _wrap(() async {
      final res = await _dio.put<Map<String, dynamic>>(
        '/v1/admin/app-config',
        data: body,
        options: _auth,
      );
      return res.data!;
    });
  }
}
