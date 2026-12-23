/// Page furniture and surfaces from paper_clay, and the few words Palimpsest
/// adds to them.
library;

export 'package:paper_clay/common.dart';
export 'package:paper_clay/surfaces.dart';

/// "1 change", "3 changes"; [many] for irregular plurals.
String plural(int n, String one, [String? many]) =>
    '$n ${n == 1 ? one : many ?? '${one}s'}';
