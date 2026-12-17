import 'package:flutter/material.dart';

import 'audio_handler.dart';
import 'store.dart';

late ByteAudioHandler audioHandler;
final store = LibraryStore();

/// App accent colour (theme), changed from the Library page.
final accentColor = ValueNotifier<Color>(const Color(0xFF1ED760));
