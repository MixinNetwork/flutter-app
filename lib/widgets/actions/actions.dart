import 'package:material_ui/material_ui.dart';

import 'command_palette_action.dart';
import 'create_circle_action.dart';
import 'create_conversation_action.dart';
import 'create_group_conversation_action.dart';

class EscapeIntent extends Intent {
  const new();
}

class CreateConversationIntent extends Intent {
  const new();
}

class CreateGroupConversationIntent extends Intent {
  const new();
}

class CreateCircleIntent extends Intent {
  const new();
}

class ToggleCommandPaletteIntent extends Intent {
  const new();
}

class MixinAppActions extends StatelessWidget {
  const new({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) => Actions(
    actions: {
      CreateConversationIntent: CreateConversationAction(context),
      CreateGroupConversationIntent: CreateGroupConversationAction(context),
      CreateCircleIntent: CreateCircleAction(context),
      ToggleCommandPaletteIntent: CommandPaletteAction(context),
    },
    child: child,
  );
}
