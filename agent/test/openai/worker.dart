import 'dart:io';
import '../../tool/openai_l0.dart';

Future<void> main(List<String> args) async {
  await rehearse(Directory(args.first), int.parse(args.last));
}
