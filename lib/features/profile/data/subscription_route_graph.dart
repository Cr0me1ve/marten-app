/// Returns the nodes in dependency cycles without using the call stack.
/// A cyclic route cannot be safely repaired by choosing another detour.
Set<String> cyclicSubscriptionRoutes(Map<String, Iterable<String>> graph) {
  final edges = {
    for (final entry in graph.entries) entry.key: entry.value.where(graph.containsKey).toList(growable: false),
  };
  final visited = <String>{};
  final finished = <String>[];
  for (final root in edges.keys) {
    if (!visited.add(root)) continue;
    final stack = <({String tag, Iterator<String> children})>[(tag: root, children: edges[root]!.iterator)];
    while (stack.isNotEmpty) {
      final frame = stack.last;
      if (frame.children.moveNext()) {
        final child = frame.children.current;
        if (visited.add(child)) stack.add((tag: child, children: edges[child]!.iterator));
      } else {
        finished.add(frame.tag);
        stack.removeLast();
      }
    }
  }
  final parents = {for (final tag in edges.keys) tag: <String>[]};
  for (final entry in edges.entries) {
    for (final child in entry.value) {
      parents[child]!.add(entry.key);
    }
  }
  visited.clear();
  final cyclic = <String>{};
  for (final root in finished.reversed) {
    if (!visited.add(root)) continue;
    final component = <String>[];
    final pending = [root];
    while (pending.isNotEmpty) {
      final tag = pending.removeLast();
      component.add(tag);
      for (final parent in parents[tag]!) {
        if (visited.add(parent)) pending.add(parent);
      }
    }
    if (component.length > 1 || edges[root]!.contains(root)) cyclic.addAll(component);
  }
  return cyclic;
}
