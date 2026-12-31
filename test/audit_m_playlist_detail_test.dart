import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/screens/playlists_screen.dart';

void main() {
  test('M26 未确认存在性不判失效，确认缺失且曲库非空才判', () {
    expect(
      playlistEntryMissing(
        inLibrary: false,
        isOnline: false,
        exists: null,
        libraryEmpty: false,
      ),
      isFalse,
    );
    expect(
      playlistEntryMissing(
        inLibrary: false,
        isOnline: false,
        exists: false,
        libraryEmpty: false,
      ),
      isTrue,
    );
    expect(
      playlistEntryMissing(
        inLibrary: false,
        isOnline: false,
        exists: false,
        libraryEmpty: true,
      ),
      isFalse,
    );
    expect(
      playlistEntryMissing(
        inLibrary: true,
        isOnline: false,
        exists: false,
        libraryEmpty: false,
      ),
      isFalse,
    );
  });
}
