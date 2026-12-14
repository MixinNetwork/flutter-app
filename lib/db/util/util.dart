import 'package:drift/drift.dart';

final maxLimit = _MaxLimit();

class _MaxLimit extends Limit {
  new() : super(0, null);

  @override
  void writeInto(GenerationContext context) {
    // do nothing;
  }
}

const ignoreWhere = CustomExpression<bool>('true');

const ignoreOrderBy = OrderBy([]);
