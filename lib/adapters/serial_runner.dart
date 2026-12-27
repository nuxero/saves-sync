import 'dart:async';

/// Runs async jobs one at a time, in the order they were added. A failing job
/// does not stop later jobs.
///
/// A copy of `AsyncQueue` in `lib/data`: `adapters` may not import `data`
/// (layer rule), and moving the class to `domain` is outside this spec.
class SerialRunner {
  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(Future<T> Function() job) {
    final Completer<T> done = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        done.complete(await job());
      } catch (e, st) {
        done.completeError(e, st);
      }
    });
    return done.future;
  }
}
