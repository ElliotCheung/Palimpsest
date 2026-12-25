/// "1 change", "3 changes"; [many] for irregular plurals.
String plural(int n, String one, [String? many]) =>
    '$n ${n == 1 ? one : many ?? '${one}s'}';
