"""Per-key serialization without retaining a lock for every model ever requested."""

from contextlib import contextmanager
import threading


class KeyedLocks:
    def __init__(self):
        self._guard = threading.Lock()
        self._entries = {}

    @contextmanager
    def hold(self, key):
        # Count waiters before acquiring: removing a lock while another caller
        # waits on it would allow two different locks to protect the same model.
        with self._guard:
            lock, users = self._entries.get(key, (threading.Lock(), 0))
            self._entries[key] = (lock, users + 1)
        try:
            with lock:
                yield
        finally:
            with self._guard:
                _, users = self._entries[key]
                if users == 1:
                    del self._entries[key]
                else:
                    self._entries[key] = (lock, users - 1)
