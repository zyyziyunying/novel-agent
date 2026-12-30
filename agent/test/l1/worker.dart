import 'dart:io';
import '../../tool/openai_l1.dart';

Future<void> main(List<String> args) async {
  await rehearseL1(Directory(args.first), port: int.parse(args.last));
}
