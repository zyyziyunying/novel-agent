import 'dart:io';

import '../../tool/l0.dart';

Future<void> main(List<String> args) async {
  try {
    final result = await rehearseL0(Directory(args[0]), int.parse(args[1]));
    exitCode = result['complete'] ? 0 : 1;
  } on Object {
    exitCode = 64;
  }
}
