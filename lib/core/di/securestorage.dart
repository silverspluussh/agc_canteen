import 'package:flutter_secure_storage/flutter_secure_storage.dart';

AndroidOptions _getAndroidOptions() =>
    AndroidOptions(encryptedSharedPreferences: true, resetOnError: true);

const String _expirationKey = 'token_expiration';

IOSOptions _getIosOptions() => const IOSOptions();

class SecureStorage {
  final storage = FlutterSecureStorage(
    iOptions: _getIosOptions(),
    aOptions: _getAndroidOptions(),
  );

  Future writeSecureData(String key, String value) async {
    await storage.write(key: key, value: value);
  }

  Future writeSecureToken(String value, {DateTime? expiresAt}) async {
    final expirationTime =
        expiresAt ?? DateTime.now().add(const Duration(hours: 168));

    await storage.write(key: 'access_token', value: value);
    await storage.write(
      key: _expirationKey,
      value: expirationTime.toIso8601String(),
    );
  }

  Future writeSecureRefreshToken(String value, {DateTime? expiresAt}) async {
    if (expiresAt == null) {
      await storage.write(key: 'refresh_token', value: value);
      await storage.delete(key: 'refresh_token_expiration');
      return;
    }

    await storage.write(key: 'refresh_token', value: value);
    await storage.write(
      key: 'refresh_token_expiration',
      value: expiresAt.toIso8601String(),
    );
  }

  Future<String?> readSecureRefreshToken() async {
    final expirationTime = await storage.read(key: 'refresh_token_expiration');
    if (expirationTime != null) {
      final expirationDateTime = DateTime.tryParse(expirationTime);
      if (expirationDateTime != null &&
          expirationDateTime.isBefore(DateTime.now())) {
        return null;
      }
    }
    return await storage.read(key: 'refresh_token');
  }

  Future<String?> readSecureData(String key) async {
    final expirationTime = await storage.read(key: _expirationKey);
    if (expirationTime == null) return null;
    final expirationDateTime = DateTime.parse(expirationTime);
    if (expirationDateTime.isBefore(DateTime.now())) return null;
    return await storage.read(key: key);
  }

  Future<void> deleteSecureData(String key) async =>
      await storage.delete(key: key);

  Future<void> clearSecureData() async => await storage.deleteAll();

  //save email and add expiry of 12 hours
  Future<void> writeSecureEmail(String email) async {
    final expirationTime = DateTime.now().add(const Duration(hours: 168));
    await storage.write(key: 'email', value: email);
    await storage.write(
      key: 'email_expiration',
      value: expirationTime.toIso8601String(),
    );
  }

  Future<String?> readSecureEmail() async {
    final expirationTime = await storage.read(key: 'email_expiration');
    if (expirationTime == null) return null;
    final expirationDateTime = DateTime.parse(expirationTime);
    if (expirationDateTime.isBefore(DateTime.now())) return null;
    return await storage.read(key: 'email') ?? 'No email found!';
  }

  Future<void> deleteSecureEmail() async => await storage.delete(key: 'email');

  Future<void> clearSecureEmail() async => await storage.deleteAll();

  Future<void> writeSecurePhone(String phone) async {
    final expirationTime = DateTime.now().add(const Duration(hours: 168));
    await storage.write(key: 'phone', value: phone);
    await storage.write(
      key: 'phone_expiration',
      value: expirationTime.toIso8601String(),
    );
  }

  Future<String?> readSecurePhone() async {
    final expirationTime = await storage.read(key: 'phone_expiration');
    if (expirationTime == null) return null;
    final expirationDateTime = DateTime.parse(expirationTime);
    if (expirationDateTime.isBefore(DateTime.now())) return null;
    return await storage.read(key: 'phone') ?? 'No phone found!';
  }

  Future<void> deleteSecurePhone() async => await storage.delete(key: 'phone');

  Future<void> clearSecurePhone() async => await storage.deleteAll();

  Future<void> writeAdminCredentials(String email, String passwordHash) async {
    await storage.write(key: 'admin_email', value: email);
    await storage.write(key: 'admin_pass_hash', value: passwordHash);
  }

  Future<String?> readAdminEmail() async {
    return await storage.read(key: 'admin_email');
  }

  Future<String?> readAdminPassHash() async {
    return await storage.read(key: 'admin_pass_hash');
  }

  Future<void> clearAdminCredentials() async {
    await storage.delete(key: 'admin_email');
    await storage.delete(key: 'admin_pass_hash');
  }
}
