# Sukusho style guide

Use the components and tokens below for new screens. Preview Classic and Glass in light and dark at default window size, and Chip when a card or list surface changes. Keep controls, saved settings, shortcuts and disabled states consistent across themes.

## Type and wording

- Use `DS.TypeScale` from `DesignTokens.swift`. Cards use 13 pt medium with crisp, unshadowed text. List and Command Palette titles use 13 pt regular. Use `DS.TypeScale.inspectorTitle` for 15 pt medium inspector titles. Keep metadata at 12 pt regular, editor field labels at 11 pt regular and badges at 10 pt medium.
- Use 11 pt semibold Title Case for inspector section headers. Window, sidebar and Settings titles, buttons and menu items also use Title Case. Avoid all-caps headings and numbered section labels. Use sentence case for field labels, toggle labels, descriptions and tooltips. Capitalize names and acronyms such as WebP and OCR. Write full sentences with periods.
- Put each fact where it helps someone act. In Pipelines, show the preset name, the transformations and the destination once per card. Keep run-specific settings when they explain how a result was produced.

## Layout and materials

- Use `DS.Space`: 2, 4, 6, 8, 10, 12, 16 and 24 pt. `InspectorMetrics` defines inspector insets and row gaps. Use `InspectorSection` and `InspectorGroupBreak` to separate sections with whitespace. Use 28 pt pill fields in inspectors and 26 pt segmented controls in Settings.
- Show a selected Library card or Pipelines card with a stronger shadow and a faint light edge (`LibraryCardDepth.selected`), never an accent ring; Increase Contrast keeps a 2 pt ring in the text colour. List rows keep `LibraryCardBorder`'s outline for selection. Classic and Glass stock cards use a 16 pt radius, list sheets use 14 pt, and Chip uses square corners. Keep nested corners concentric by subtracting the inset from the outer radius. Chip keeps its paper grain on Library captions.
- Use `Palette` and `AppTheme` for ink, fills and materials. Keep text on a card, frost or plate over Glass wallpaper. Use accent for outlines, active switches and a single primary action. Keep Drop Zone drag hover and Command Palette selection strongly highlighted. Keep status badges such as Edited and Beta neutral. Use color for functional states such as recording, destructive actions, warnings and success.
- Pipelines is an editor surface. Its cards and inspector use Glass in both appearances, with opaque surfaces under Reduce Transparency or Increase Contrast.

## Controls and inspectors

- Use `InspectorSegmented` for short sets of choices and menus for longer or dynamic lists. Use a single hit target for an effect’s name and `InspectorToggle`, with reset as a separate button. Expose the heading and switch separately to VoiceOver. Expand the effect’s settings beneath its header. Keep shared frame controls below the effects, and use the layout’s conditions to show a control only when it applies. Use `InspectorToggleRow` for a setting within a section.
- Use `GlassCapsuleButton` for workspace actions, `InspectorActionButton` for inspector fields and `InspectorIconButton`, `InspectorResetButton` or `InspectorClearButton` for accessories. Keep visible labels where the action would otherwise be unclear and preserve button roles, keyboard access and accessibility names.
- Use `GlassCapsuleButton` for result and status card actions, with accent reserved for the primary action.
- Use secondary labels and primary values for read-only metadata, with whitespace between rows. Use `LibraryInspectorPlaceholder` when nothing is selected and `ContentUnavailableView` for an empty canvas. Use a short hint that tells the person what they can do.
