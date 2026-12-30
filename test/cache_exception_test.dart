import 'package:mediastash/mediastash.dart';
import 'package:test/test.dart';

void main() {
  final secretUri =
      Uri.parse('https://user:pw@cdn.example.com:8443/a/b.jpg?token=abc#frag');

  test('toString keeps the location and drops the secrets', () {
    final text = CacheHttpException(403, uri: secretUri).toString();
    expect(
      text,
      'CacheHttpException: Request failed with status 403 '
      '(https://cdn.example.com:8443/a/b.jpg)',
    );
  });

  test('toString names the cause type but not its text', () {
    final text = CacheNetworkException(
      'Connection failed',
      cause: StateError('GET $secretUri failed'),
    ).toString();
    expect(text, contains('[cause: StateError]'));
    expect(text, isNot(contains('abc')));
  });

  test('toString hides the content of a data URI', () {
    final text = CacheStorageException(
      'Write failed',
      uri: Uri.parse('data:text/plain,secret'),
    ).toString();
    expect(text, contains('data:<redacted>'));
    expect(text, isNot(contains('secret')));
  });

  test('every subtype is a CacheException with its own name', () {
    final errors = <String, CacheException>{
      'CacheHttpException': const CacheHttpException(500),
      'CacheNetworkException': const CacheNetworkException('x'),
      'CacheTimeoutException':
          const CacheTimeoutException('x', timeout: Duration(seconds: 1)),
      'CacheStorageException': const CacheStorageException('x'),
      'CacheCancelledException': const CacheCancelledException(),
      'CacheClosedException': const CacheClosedException(),
    };
    errors.forEach((name, error) {
      expect(error.toString(), startsWith('$name: '));
    });
  });
}
