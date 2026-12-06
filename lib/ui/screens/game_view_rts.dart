import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:provider/provider.dart';
import '../../data/models/player_character.dart';
import '../../data/models/village.dart';
import '../../engines/game_manager.dart';
import '../../engines/save_engine.dart';
import '../../engines/victory_engine.dart';
import '../../providers/game_provider.dart';
import '../../purchases/full_game.dart';
import '../map/map_view.dart';
import '../panels/cargo_panel.dart';
import '../panels/travel_panel.dart';
import 'city_screen.dart';
import '../panels/warband_panel.dart';
import '../components/rts_hud.dart';
import '../components/game_over_overlay.dart';
import 'battle/countryball_battle_screen.dart';
import 'victory_screen.dart';

Future<void> saveAndReturnToMenu(GameManager game) async {
  if (!await SaveEngine.saveGame(game)) {
    throw StateError('Could not save campaign');
  }
  game.resetGame();
}

class CampaignSaveWarning extends StatelessWidget {
  const CampaignSaveWarning({super.key, required this.game});

  final GameManager game;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: game.campaignSaveFailed,
      builder: (context, failed, _) {
        if (!failed) return const SizedBox.shrink();
        final colors = Theme.of(context).colorScheme;
        return Material(
          color: colors.errorContainer,
          borderRadius: BorderRadius.circular(8),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                Expanded(
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      'Could not save campaign',
                      style: TextStyle(color: colors.onErrorContainer),
                    ),
                  ),
                ),
                TextButton(
                  onPressed: () => SaveEngine.saveGame(game),
                  child: const Text('Retry'),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class RtsGameView extends StatefulWidget {
  const RtsGameView({super.key});

  @override
  State<RtsGameView> createState() => _RtsGameViewState();
}

class _RtsGameViewState extends State<RtsGameView> {
  String? _toastMessage;
  bool _showWarband = false;
  bool _showCargo = false;
  bool _returningToMenu = false;
  bool _showCityPanel = true;
  /// The travel panel's drawn height. It grows with an encounter, so it is measured.
  double _travelPanelHeight = 0;

  @override
  void initState() {
    super.initState();
  }

  void _showToast(String message) {
    setState(() => _toastMessage = message);
    Future.delayed(const Duration(seconds: 2), () {
      if (mounted) setState(() => _toastMessage = null);
    });
  }

  void _onVillageTapped(Village village) async {
    final game = GameManager.shared;
    final pc = game.playerCharacter;
    if (pc == null) return;

    if (pc.state == PlayerState.atCity && pc.currentCityId != null) {
      if (village.id == pc.currentCityId) {
        // Tapped current city — toggle city panel
        setState(() => _showCityPanel = !_showCityPanel);
      } else if (game.areNeighbors(pc.currentCityId!, village.id)) {
        // Tapped connected city — just go there, Bannerlord style
        final moved = await allowCity(context, pc, village.id,
            travel: () => game.startTravel(village.id));
        if (!mounted || !moved) return;
        setState(() => _showCityPanel = false);
      } else {
        _showToast('No road to ${game.getVillageDisplayName(village)}');
      }
    }
  }

  void _leaveCity() {
    // Just close city panel so player sees the map and can tap a destination
    setState(() => _showCityPanel = false);
  }

  void _showMenuDialog() {
    if (_returningToMenu) return;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1A1A1A),
        title: const Text('Menu', style: TextStyle(color: Colors.white)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.exit_to_app, color: Colors.red),
              title: const Text('Return to Menu', style: TextStyle(color: Colors.white)),
              onTap: () async {
                if (_returningToMenu || ModalRoute.of(ctx)?.isCurrent != true) return;
                _returningToMenu = true;
                Navigator.of(ctx).pop();
                try {
                  await saveAndReturnToMenu(GameManager.shared);
                } catch (error) {
                  debugPrint('Return to menu save failed: $error');
                  if (mounted) _showToast('Could not save. Please try again.');
                } finally {
                  _returningToMenu = false;
                }
              },
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
  }

  // Track previous state to auto-open city panel on arrival
  PlayerState? _prevState;

  @override
  Widget build(BuildContext context) {
    return Consumer<GameProvider>(
      builder: (context, provider, _) {
        final game = provider.gameManager;
        final pc = game.playerCharacter;

        if (pc == null) {
          return const Scaffold(
            backgroundColor: Colors.black,
            body: Center(child: CircularProgressIndicator()),
          );
        }

        // Consume pending notifications from game engine
        if (game.pendingNotifications.isNotEmpty) {
          final notifications = List<String>.from(game.pendingNotifications);
          game.pendingNotifications.clear();
          WidgetsBinding.instance.addPostFrameCallback((_) {
            for (final msg in notifications) {
              _showToast(msg);
            }
          });
        }

        // Auto-open city panel when arriving at a city
        if (_prevState == PlayerState.traveling && pc.state == PlayerState.atCity) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) setState(() => _showCityPanel = true);
          });
        }
        _prevState = pc.state;

        final isAtCity = pc.state == PlayerState.atCity && game.playerCurrentCity != null;
        final isTraveling = pc.state == PlayerState.traveling;
        final screenHeight = MediaQuery.of(context).size.height;

        return Scaffold(
          backgroundColor: Colors.black,
          body: Stack(
            children: [
              // Map — always full screen
              Positioned.fill(
                child: _buildMap(
                  game,
                  pc,
                  // Keep the map credit above the panel that covers the map's bottom edge.
                  creditBottomInset: isAtCity
                      ? (_showCityPanel
                          ? screenHeight * 0.55
                          : MediaQuery.of(context).padding.bottom + 60)
                      : (isTraveling ? _travelPanelHeight : 0),
                ),
              ),

              // Bottom panel: city or travel
              if (isAtCity && _showCityPanel)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  height: screenHeight * 0.55,
                  child: _buildCityBottomPanel(game, pc),
                ),

              if (isTraveling)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: _HeightReporter(
                    onHeight: (h) {
                      if (mounted) setState(() => _travelPanelHeight = h);
                    },
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(height: 1, color: Colors.white.withValues(alpha: 0.15)),
                        ConstrainedBox(
                          constraints: BoxConstraints(maxHeight: screenHeight * 0.40),
                          child: TravelPanel(
                            player: pc,
                            encounter: game.currentEncounter,
                            onDismissEncounter: () => game.dismissEncounter(),
                            showToast: _showToast,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),

              // Hint bar when map is visible at city (city panel closed)
              if (isAtCity && !_showCityPanel)
                Positioned(
                  left: 16,
                  right: 16,
                  bottom: MediaQuery.of(context).padding.bottom + 12,
                  child: _buildMapHintBar(game),
                ),

              // HUD overlay — always on top
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: RtsHud(
                  onWarbandTap: () => setState(() { _showWarband = !_showWarband; _showCargo = false; }),
                  onCargoTap: () => setState(() { _showCargo = !_showCargo; _showWarband = false; }),
                  onMenuTap: () => _showMenuDialog(),
                ),
              ),

              // Warband panel overlay
              if (_showWarband)
                Positioned(
                  top: 60,
                  left: 16,
                  right: 16,
                  child: Material(
                    color: Colors.transparent,
                    child: WarbandPanel(
                      onClose: () => setState(() => _showWarband = false),
                    ),
                  ),
                ),

              // Cargo panel overlay
              if (_showCargo)
                Positioned(
                  top: 60,
                  left: 16,
                  right: 16,
                  child: Material(
                    color: Colors.transparent,
                    child: CargoPanel(
                      player: pc,
                      onClose: () => setState(() => _showCargo = false),
                    ),
                  ),
                ),

              // Toast
              if (_toastMessage != null) _buildToast(),

              Positioned(
                top: MediaQuery.paddingOf(context).top + 40,
                left: 16,
                right: 16,
                child: CampaignSaveWarning(game: game),
              ),

              // Battle screen overlay
              if (game.pendingBattles.any((b) =>
                  b.attackerOwnerId == 'player' || b.defenderOwnerId == 'player'))
                CountryballBattleScreen(
                  key: ValueKey(game.pendingBattles
                      .firstWhere((b) =>
                          b.attackerOwnerId == 'player' || b.defenderOwnerId == 'player')
                      .id),
                  record: game.pendingBattles.firstWhere((b) =>
                      b.attackerOwnerId == 'player' || b.defenderOwnerId == 'player'),
                  onDismiss: () => setState(() {}),
                ),

              // Game over overlay
              if (game.isGameOver)
                const Positioned.fill(
                  child: GameOverOverlay(),
                ),
              if (game.getWinner() != null)
                VictoryScreen(key: ValueKey(game.getWinner()!.id), winner: game.getWinner()!),
            ],
          ),
        );
      },
    );
  }

  Widget _buildMap(GameManager game, PlayerCharacter pc, {double creditBottomInset = 0}) {
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF1A2A1A), Color(0xFF0D1A0D), Color(0xFF152015)],
        ),
      ),
      child: MapView(
        selectedVillage: game.playerCurrentCity,
        goalCityId: game.goalCityIdFor('player'),
        onVillageSelected: _onVillageTapped,
        onArmySelected: (_) {},
        creditBottomInset: creditBottomInset,
      ),
    );
  }

  /// Bottom panel for city — pixel art header + tabs
  Widget _buildCityBottomPanel(GameManager game, PlayerCharacter pc) {
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF0D0D0D).withValues(alpha: 0.95),
        borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
        border: Border(top: BorderSide(color: Colors.white.withValues(alpha: 0.1))),
      ),
      child: Column(
        children: [
          // Drag handle
          Center(
            child: Container(
              margin: const EdgeInsets.only(top: 8, bottom: 4),
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: Colors.white24,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          Expanded(
            child: ClipRRect(
              borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
              child: CityScreen(
                city: game.playerCurrentCity!,
                player: pc,
                onLeave: _leaveCity,
                showToast: _showToast,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Opens the current city and shows the next campaign goal.
  Widget _buildMapHintBar(GameManager game) {
    final cityName = game.getVillageDisplayName(game.playerCurrentCity!);
    return MapGoalHintBar(
      game: game,
      cityName: cityName,
      openCity: () => setState(() => _showCityPanel = true),
    );
  }

  Widget _buildToast() {
    return Positioned(
      top: MediaQuery.of(context).padding.top + 50,
      left: 0,
      right: 0,
      child: Center(
        child: AnimatedOpacity(
          opacity: _toastMessage != null ? 1.0 : 0.0,
          duration: const Duration(milliseconds: 200),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.85),
              borderRadius: BorderRadius.circular(20),
            ),
            child: Text(
              _toastMessage ?? '',
              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w500),
            ),
          ),
        ),
      ),
    );
  }
}

/// Reports its child's laid-out height after the frame, when it changes.
class _HeightReporter extends SingleChildRenderObjectWidget {
  final ValueChanged<double> onHeight;

  const _HeightReporter({required this.onHeight, required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderHeightReporter(onHeight);

  @override
  void updateRenderObject(BuildContext context, _RenderHeightReporter renderObject) {
    renderObject.onHeight = onHeight;
  }
}

class _RenderHeightReporter extends RenderProxyBox {
  _RenderHeightReporter(this.onHeight);

  ValueChanged<double> onHeight;
  double? _last;

  @override
  void performLayout() {
    super.performLayout();
    final height = size.height;
    if (height == _last) return;
    _last = height;
    WidgetsBinding.instance.addPostFrameCallback((_) => onHeight(height));
  }
}

class MapGoalHintBar extends StatelessWidget {
  final GameManager game;
  final String cityName;
  final VoidCallback openCity;

  const MapGoalHintBar({super.key, required this.game, required this.cityName, required this.openCity});

  String get _hint {
    final objective = game.unfinishedObjectivesFor('player').firstOrNull;
    if (objective != null) {
      if (objective.targetAmount <= 1) return objective.description;
      return '${objective.description} ${objective.currentAmount}/${objective.targetAmount}';
    }
    final best = VictoryEngine.getAllProgress(game, 'player')
        .reduce((a, b) => a.progress >= b.progress ? a : b);
    return '${best.type.emoji} ${best.type.displayName} ${(best.progress * 100).round()}%';
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF1A1A1A).withValues(alpha: 0.95),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white.withValues(alpha: 0.1)),
      ),
      child: Row(
        children: [
          Flexible(child: GestureDetector(
            onTap: openCity,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.location_city, color: Colors.amber, size: 18),
                const SizedBox(width: 8),
                Flexible(child: Text(
                  cityName,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600),
                )),
                const SizedBox(width: 4),
                const Icon(Icons.keyboard_arrow_up, color: Colors.white38, size: 18),
              ],
            ),
          )),
          const SizedBox(width: 8),
          Expanded(child: Text(
            _hint,
            textAlign: TextAlign.end,
            style: const TextStyle(color: Colors.white70, fontSize: 12),
          )),
        ],
      ),
    );
  }
}
