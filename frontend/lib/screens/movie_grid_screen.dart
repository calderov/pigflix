import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../models/movie.dart';
import '../services/admin_session.dart';
import '../services/api_service.dart';
import '../services/image_disk_cache.dart';
import '../services/remote_control_service.dart';
import '../services/route_observer.dart';
import '../widgets/cached_poster_image.dart';
import '../widgets/poster_placeholder.dart';
import 'movie_detail_screen.dart';

// Must match the GridView.builder's own padding/gridDelegate constants below
// — used to independently work out how many columns Flutter will lay the
// grid out with (and each row's pixel height), so arrow-key navigation can
// move by the right amount and scroll a far-off-screen tile into view.
const double _gridPadding = 16;
const double _gridMaxCrossAxisExtent = 220;
const double _gridCrossAxisSpacing = 16;
const double _gridMainAxisSpacing = 16;
const double _gridChildAspectRatio = 0.6;

class MovieGridScreen extends StatefulWidget {
  const MovieGridScreen({super.key});

  @override
  State<MovieGridScreen> createState() => _MovieGridScreenState();
}

class _MovieGridScreenState extends State<MovieGridScreen> with RouteAware {
  final ApiService _api = ApiService();
  late Future<List<Movie>> _moviesFuture;
  List<Movie> _allMovies = [];
  String _query = '';
  Set<String> _selectedGenres = {};

  final FocusNode _gridFocusNode = FocusNode(debugLabel: 'movie grid');
  final FocusNode _searchFocusNode = FocusNode(debugLabel: 'search field');
  final FocusNode _filterButtonFocusNode = FocusNode(
    debugLabel: 'genre filter button',
  );
  final TextEditingController _searchController = TextEditingController();
  final ScrollController _gridScrollController = ScrollController();
  // Guards against the search field's onChanged firing (and re-broadcasting
  // right back out) as a side effect of _searchController.text being set
  // programmatically below — TextField's onChanged fires on any controller
  // value change, not just actual keystrokes.
  bool _syncingSearchFromRemote = false;
  int _focusedTileIndex = 0;
  int _crossAxisCount = 1;
  // Pixel distance from one row's top edge to the next row's top edge
  // (tile height + mainAxisSpacing). Recomputed on every layout alongside
  // _crossAxisCount; used to compute exactly how far to scroll to reveal
  // the focused tile, however far off-screen it is.
  double _rowStride = 0;

  StreamSubscription<Map<String, dynamic>>? _remoteSub;

  @override
  void initState() {
    super.initState();
    _moviesFuture = _load();
    _gridFocusNode.addListener(_onGridFocusChange);
    _remoteSub = RemoteControlService.instance.commandStream.listen(
      _handleRemoteCommand,
    );
    _broadcastScreenState();
  }

  void _broadcastScreenState() {
    RemoteControlService.instance.sendScreenState(
      'grid',
      searchQuery: _query,
      availableGenres: _availableGenres,
      selectedGenres: _selectedGenres.toList(),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    routeObserver.subscribe(this, ModalRoute.of(context)! as PageRoute);
  }

  @override
  void dispose() {
    routeObserver.unsubscribe(this);
    _remoteSub?.cancel();
    _prefetchDebounce?.cancel();
    _gridFocusNode.removeListener(_onGridFocusChange);
    _gridFocusNode.dispose();
    _searchFocusNode.dispose();
    _filterButtonFocusNode.dispose();
    _searchController.dispose();
    _gridScrollController.dispose();
    super.dispose();
  }

  // Popping back here from the detail screen doesn't re-run initState (this
  // is the same, already-existing screen instance), so without this the
  // paired remote would keep showing the detail screen's controls after the
  // user (or a remote "back" command) navigated back to the grid.
  @override
  void didPopNext() => _broadcastScreenState();

  // Navigator.push keeps this screen's State alive underneath whatever's
  // pushed on top of it, so its commandStream subscription would otherwise
  // keep reacting to remote commands even while the detail/player screen is
  // the one actually visible (e.g. a remote "select" sent from the detail
  // screen would also open whatever tile happens to be grid-focused here).
  void _handleRemoteCommand(Map<String, dynamic> msg) {
    if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? false)) return;
    final movies = _filtered;
    if (msg['type'] == 'search_query') {
      final query = msg['query'] as String? ?? '';
      _syncingSearchFromRemote = true;
      _searchController.text = query;
      _syncingSearchFromRemote = false;
      setState(() => _query = query);
      _broadcastScreenState();
      return;
    }
    if (msg['type'] == 'genre_filter') {
      final genres = (msg['genres'] as List<dynamic>? ?? [])
          .cast<String>()
          .toSet();
      setState(() => _selectedGenres = genres);
      _broadcastScreenState();
      return;
    }
    if (msg['type'] != 'command' || movies.isEmpty) return;
    switch (msg['action']) {
      case 'move_up':
        _moveFocusVertical(-1, movies.length);
      case 'move_down':
        _moveFocusVertical(1, movies.length);
      case 'move_left':
        _moveFocusHorizontal(-1, movies.length);
      case 'move_right':
        _moveFocusHorizontal(1, movies.length);
      case 'select':
        _openMovie(movies[_clampFocusIndex(_focusedTileIndex, movies.length)]);
    }
  }

  void _onGridFocusChange() => setState(() {});

  Future<List<Movie>> _load() async {
    final movies = await _api.fetchMovies();
    setState(() => _allMovies = movies);
    // The initial broadcast (from initState) fires before movies are
    // loaded, so a paired remote connecting shortly after would otherwise
    // be handed a stale "no genres available yet" screen state forever,
    // since nothing else re-broadcasts once loading finishes.
    _broadcastScreenState();
    return movies;
  }

  // Warms Flutter's in-memory decoded-image cache for a movie's backdrop —
  // a disk-cache hit alone still has to decode the JPEG and upload it to
  // the GPU the first time it's shown in this process, which is otherwise
  // visible as a brief delay opening the detail screen, since the backdrop
  // (unlike the poster) is never rendered anywhere before that. No-op
  // off-Linux: ImageDiskCache.cachedFilePath resolves to null there, same
  // as everywhere else this cache is used.
  void _prefetchBackdrop(Movie movie) {
    final url = movie.backdropUrl;
    if (url == null) return;
    ImageDiskCache.cachedFilePath(url).then((path) {
      if (path == null || !mounted) return;
      precacheImage(FileImage(File(path)), context);
    });
  }

  // Debounces the prefetch above to only the tile the user is actually
  // lingering on (hovered with the mouse, or landed on via keyboard focus)
  // rather than every tile GridView.builder happens to build while
  // scrolling — without this, fast mouse movement across a row (or a
  // held-down arrow key) would re-trigger it for every tile passed over,
  // flooding Flutter's 100MB image cache with backdrops for movies that
  // were never actually going to be opened and evicting ones that were.
  // Passing null (e.g. on hover-exit) just cancels any pending prefetch
  // without scheduling a new one.
  Timer? _prefetchDebounce;

  void _scheduleBackdropPrefetch(Movie? movie) {
    _prefetchDebounce?.cancel();
    if (movie == null) return;
    _prefetchDebounce = Timer(
      const Duration(milliseconds: 100),
      () => _prefetchBackdrop(movie),
    );
  }

  List<Movie> get _filtered {
    Iterable<Movie> result = _allMovies;
    if (_query.isNotEmpty) {
      final q = _query.toLowerCase();
      result = result.where((m) => m.title.toLowerCase().contains(q));
    }
    if (_selectedGenres.isNotEmpty) {
      result = result.where((m) => m.genres.any(_selectedGenres.contains));
    }
    return result.toList();
  }

  List<String> get _availableGenres {
    final genres = _allMovies.expand((m) => m.genres).toSet().toList();
    genres.sort();
    return genres;
  }

  void _openMovie(Movie movie) {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => MovieDetailScreen(movie: movie)));
  }

  /// Mirrors `SliverGridDelegateWithMaxCrossAxisExtent`'s own column-count
  /// and row-height formulas, so arrow-key navigation moves by exactly one
  /// visual row/column, and so a tile that's scrolled off-screen (e.g. by a
  /// mouse-wheel scroll unrelated to keyboard focus) can be found again:
  /// `GridView.builder` only ever builds items near the current scroll
  /// position, so `Scrollable.ensureVisible` can't reveal a tile that was
  /// never built in the first place — we have to scroll there ourselves
  /// first (see `_revealFocusedTile`), which means knowing where "there" is.
  void _updateGridMetrics(double maxWidth) {
    final availableWidth = maxWidth - _gridPadding * 2;
    final columns = math.max(
      1,
      (availableWidth / (_gridMaxCrossAxisExtent + _gridCrossAxisSpacing))
          .ceil(),
    );
    final usableCrossAxisExtent = math.max(
      0.0,
      availableWidth - _gridCrossAxisSpacing * (columns - 1),
    );
    final childCrossAxisExtent = usableCrossAxisExtent / columns;
    final childMainAxisExtent = childCrossAxisExtent / _gridChildAspectRatio;

    _crossAxisCount = columns;
    _rowStride = childMainAxisExtent + _gridMainAxisSpacing;
  }

  int _clampFocusIndex(int index, int length) {
    if (length == 0) return 0;
    return index.clamp(0, length - 1);
  }

  void _setFocusedIndex(int newIndex) {
    setState(() {
      _focusedTileIndex = newIndex;
    });
    _revealFocusedTile(newIndex);
    final movies = _filtered;
    if (movies.isNotEmpty) {
      _scheduleBackdropPrefetch(movies[_clampFocusIndex(newIndex, movies.length)]);
    }
  }

  /// Moves keyboard focus onto the grid and selects its first tile — used
  /// wherever something hands focus over to the grid from elsewhere (the
  /// genre filter button/dialog, the search field's Enter key), rather
  /// than leaving it on whatever tile happened to be focused last.
  void _focusFirstGridItem() {
    _gridFocusNode.requestFocus();
    if (_filtered.isNotEmpty) _setFocusedIndex(0);
  }

  /// Left/right always move by one tile, clamped to the ends of the list —
  /// there's no notion of a "boundary row" for horizontal movement.
  void _moveFocusHorizontal(int delta, int length) {
    if (length == 0) return;
    final current = _clampFocusIndex(_focusedTileIndex, length);
    _setFocusedIndex(_clampFocusIndex(current + delta, length));
  }

  /// Up/down move by a full row, but — unlike horizontal movement — do
  /// *not* clamp to the nearest edge tile when there's no row in that
  /// direction: pressing Up on the top row (or Down on the bottom row)
  /// leaves the focused tile exactly where it was, rather than jumping
  /// sideways to the first/last tile overall.
  void _moveFocusVertical(int rowDelta, int length) {
    if (length == 0 || _crossAxisCount <= 0) return;

    final current = _clampFocusIndex(_focusedTileIndex, length);
    final currentRow = current ~/ _crossAxisCount;
    final totalRows = (length / _crossAxisCount).ceil();

    if (rowDelta < 0) {
      if (currentRow == 0) return; // already the top row
      _setFocusedIndex(current - _crossAxisCount);
    } else {
      if (currentRow >= totalRows - 1) return; // already the bottom row
      // The bottom row may have fewer tiles than a full row (a "ragged"
      // last row), so moving down a column that doesn't exist there lands
      // on the last tile instead of going out of bounds.
      final newIndex = math.min(current + _crossAxisCount, length - 1);
      _setFocusedIndex(newIndex);
    }
  }

  /// Brings the newly-focused tile into view with a single, minimal,
  /// animated scroll — never more than needed, whether the tile is one row
  /// away or scrolled far off-screen (e.g. by a mouse-wheel scroll, or by
  /// reversing keyboard direction after several moves the other way).
  ///
  /// An earlier version split this into two steps — an estimate-based jump
  /// (or, in a later revision, an estimate-based animation) to get a
  /// far-off-screen tile built, followed by a separate `Scrollable
  /// .ensureVisible` for a "precise" final settle. That meant two
  /// independent position calculations that could disagree by a few pixels,
  /// and *any* disagreement made the second one perform its own extra
  /// correction — visibly landing the tile in one spot and then re-scrolling
  /// it to another. Computing the destination once, ourselves, and doing
  /// one `animateTo` removes the second calculation (and the second
  /// motion) entirely.
  Future<void> _revealFocusedTile(int index) async {
    if (!_gridScrollController.hasClients || _rowStride <= 0) return;

    final position = _gridScrollController.position;

    // The first row is special-cased to always land at scroll offset 0
    // (rather than just scrolling the tile itself into view, which would
    // stop as soon as its top edge cleared the viewport, potentially
    // leaving the grid's top padding scrolled just out of sight).
    if (index < _crossAxisCount) {
      if (position.pixels == 0) return;
      await _gridScrollController.animateTo(
        0,
        duration: const Duration(milliseconds: 150),
        curve: Curves.easeOut,
      );
      return;
    }

    final tileHeight = _rowStride - _gridMainAxisSpacing;
    final targetTop = _gridPadding + (index ~/ _crossAxisCount) * _rowStride;
    final targetBottom = targetTop + tileHeight;
    final viewTop = position.pixels;
    final viewBottom = viewTop + position.viewportDimension;

    double? destination;
    if (targetTop < viewTop) {
      // Above the viewport (even partially): align its top edge to the
      // viewport's top.
      destination = targetTop;
    } else if (targetBottom > viewBottom) {
      // Below the viewport (even partially): align its bottom edge to the
      // viewport's bottom.
      destination = targetBottom - position.viewportDimension;
    }
    if (destination == null) return; // already fully visible

    await _gridScrollController.animateTo(
      destination.clamp(0.0, position.maxScrollExtent),
      duration: const Duration(milliseconds: 150),
      curve: Curves.easeOut,
    );
  }

  /// Jumps focus to the search field. Only meant to be wired up on focus
  /// nodes *other* than the search field itself, so typing "s" while
  /// actually searching is never hijacked.
  KeyEventResult _handleJumpToSearch(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey != LogicalKeyboardKey.keyS) {
      return KeyEventResult.ignored;
    }
    _searchFocusNode.requestFocus();
    return KeyEventResult.handled;
  }

  /// Opens the genre filter dialog on "f", same idea as "s" jumping to
  /// search — except here we explicitly bail out while the search field
  /// itself has focus, so a movie title containing an "f" doesn't get
  /// interrupted mid-search by the dialog popping open.
  KeyEventResult _handleJumpToFilter(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey != LogicalKeyboardKey.keyF) {
      return KeyEventResult.ignored;
    }
    if (_searchFocusNode.hasFocus) return KeyEventResult.ignored;
    _openGenreFilterDialog();
    return KeyEventResult.handled;
  }

  /// Arrow-key navigation away from the genre filter button: Up/Left go
  /// back to the search field beside it, Down/Right go to the grid. "F"
  /// also goes to the search field, rather than re-triggering the dialog
  /// this button already opens.
  KeyEventResult _handleFilterButtonKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowUp:
      case LogicalKeyboardKey.arrowLeft:
      case LogicalKeyboardKey.keyS:
        _searchFocusNode.requestFocus();
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowDown:
      case LogicalKeyboardKey.arrowRight:
        _focusFirstGridItem();
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  KeyEventResult _handleGridKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }

    final jumpedToSearch = _handleJumpToSearch(node, event);
    if (jumpedToSearch == KeyEventResult.handled) return jumpedToSearch;

    final jumpedToFilter = _handleJumpToFilter(node, event);
    if (jumpedToFilter == KeyEventResult.handled) return jumpedToFilter;

    final movies = _filtered;
    if (movies.isEmpty) return KeyEventResult.ignored;

    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowRight:
        _moveFocusHorizontal(1, movies.length);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowLeft:
        _moveFocusHorizontal(-1, movies.length);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowDown:
        _moveFocusVertical(1, movies.length);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowUp:
        _moveFocusVertical(-1, movies.length);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.enter:
      case LogicalKeyboardKey.numpadEnter:
      case LogicalKeyboardKey.space:
        _openMovie(movies[_clampFocusIndex(_focusedTileIndex, movies.length)]);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.tab:
        if (HardwareKeyboard.instance.isShiftPressed) {
          // Leave backward traversal alone — it already lands on the
          // filter button, which is still in the Tab loop.
          return KeyEventResult.ignored;
        }
        // With the pairing/admin/refresh buttons excluded from the Tab
        // loop, the grid is now the last stop in forward order. Without
        // this, pressing Tab here falls out of the Flutter view entirely
        // (to the browser's own document body) instead of cycling back
        // around, since the traversal policy doesn't wrap on its own.
        _searchFocusNode.requestFocus();
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  void _openRemotePairingDialog() {
    if (RemoteControlService.instance.isPaired.value) {
      _confirmReplaceExistingPairing();
      return;
    }
    RemoteControlService.instance.requestPairingCode();
    showDialog(context: context, builder: (_) => const _RemotePairingDialog());
  }

  /// A remote is already linked — confirm before tearing that down, rather
  /// than silently generating a new pairing code the connected phone would
  /// just fail to redeem (the backend refuses a second pairing while one is
  /// already active).
  Future<void> _confirmReplaceExistingPairing() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Remote already connected'),
        content: const Text(
          'A remote control is already linked to Pigflix. Disconnect it '
          'and pair a new one?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Disconnect'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    RemoteControlService.instance.disconnectRemote();
    RemoteControlService.instance.requestPairingCode();
    showDialog(context: context, builder: (_) => const _RemotePairingDialog());
  }

  Future<void> _openGenreFilterDialog() async {
    final result = await showDialog<Set<String>>(
      context: context,
      builder: (_) => _GenreFilterDialog(
        availableGenres: _availableGenres,
        initiallySelected: _selectedGenres,
      ),
    );
    if (result != null) {
      // "Clear filters"/"OK" always land on the grid's first tile.
      setState(() => _selectedGenres = result);
      _focusFirstGridItem();
    } else {
      // Dismissed any other way (barrier tap, Esc/back): return focus to
      // whichever tile was last selected (_focusedTileIndex is untouched
      // while the dialog is open, and defaults to 0 if nothing was ever
      // selected), rather than resetting to the first tile.
      _gridFocusNode.requestFocus();
    }
  }

  // The backend URL override below only makes sense for a desktop build
  // (Linux, Windows) — the web build's BACKEND_URL is baked into
  // index.html at deploy time and the companion app has its own separate
  // pairing flow.
  bool get _isDesktopClient =>
      !kIsWeb && (Platform.isLinux || Platform.isWindows);

  Future<void> _openSettingsDialog() async {
    final controller = TextEditingController(text: backendUrl);
    final newUrl = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Settings'),
        content: SizedBox(
          width: 360,
          child: TextField(
            controller: controller,
            autofocus: true,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(labelText: 'Backend URL'),
            onSubmitted: (value) => Navigator.of(context).pop(value),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(controller.text),
            child: const Text('Confirm'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (!mounted || newUrl == null) return;

    var url = newUrl.trim();
    if (url.endsWith('/')) url = url.substring(0, url.length - 1);
    if (url.isEmpty || url == backendUrl) return;

    backendUrl = url;
    await persistBackendUrl(url);
    setState(() => _moviesFuture = _load());
  }

  Future<void> _toggleAdmin() async {
    if (AdminSession.isAdmin.value) {
      AdminSession.isAdmin.value = false;
      return;
    }

    final unlocked = await showDialog<bool>(
      context: context,
      builder: (_) => _AdminPasswordDialog(api: _api),
    );
    if (unlocked == true) {
      AdminSession.isAdmin.value = true;
    }
  }

  @override
  Widget build(BuildContext context) {
    return FocusTraversalGroup(
      policy: OrderedTraversalPolicy(),
      child: Scaffold(
        // backgroundColor: Colors.black,
        appBar: AppBar(
          // Material 3 otherwise raises the AppBar's elevation (and paints a
          // surface tint that visibly lightens it) once the grid scrolls
          // underneath. `scrolledUnderElevation: 0` alone stops the
          // elevation change; `surfaceTintColor: Colors.transparent` belts
          // it too, so no tint can be painted regardless of elevation, and
          // pinning `backgroundColor` explicitly rules out it resolving to
          // a different value than the (otherwise theme-derived) body
          // background in any state.
          scrolledUnderElevation: 0,
          surfaceTintColor: Colors.transparent,
          backgroundColor: Theme.of(context).colorScheme.surface,
          title: Image.asset('assets/images/logo.png', height: 32),
          actions: [
            // Non-focusable, key-only: lets "S"/"F" jump to the search
            // field or open the genre filter dialog from either button
            // without adding an extra Tab stop.
            Focus(
              canRequestFocus: false,
              skipTraversal: true,
              onKeyEvent: (node, event) {
                final searchResult = _handleJumpToSearch(node, event);
                if (searchResult == KeyEventResult.handled) return searchResult;
                return _handleJumpToFilter(node, event);
              },
              child: Padding(
                padding: const EdgeInsets.only(right: 20),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // Excluded from Tab traversal entirely (unlike the
                    // search field/filter button/grid, which stay in the
                    // Tab loop) — still reachable by mouse/touch, and by
                    // the "S"/"F" key shortcuts above for search/filter.
                    ExcludeFocusTraversal(
                      child: IconButton(
                        icon: const Icon(Icons.settings_remote),
                        tooltip: 'Pair remote control',
                        onPressed: _openRemotePairingDialog,
                      ),
                    ),
                    ExcludeFocusTraversal(
                      child: ValueListenableBuilder<bool>(
                        valueListenable: AdminSession.isAdmin,
                        builder: (context, isAdmin, _) => IconButton(
                          icon: Icon(isAdmin ? Icons.lock_open : Icons.lock),
                          tooltip: isAdmin
                              ? 'Exit admin mode'
                              : 'Enter admin mode',
                          onPressed: _toggleAdmin,
                        ),
                      ),
                    ),
                    ExcludeFocusTraversal(
                      child: IconButton(
                        icon: const Icon(Icons.refresh),
                        tooltip: 'Refresh library',
                        onPressed: () =>
                            setState(() => _moviesFuture = _load()),
                      ),
                    ),
                    if (_isDesktopClient)
                      ExcludeFocusTraversal(
                        child: IconButton(
                          icon: const Icon(Icons.settings),
                          tooltip: 'Settings',
                          onPressed: _openSettingsDialog,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
          bottom: PreferredSize(
            preferredSize: const Size.fromHeight(56),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 20, 8),
              child: Row(
                children: [
                  Expanded(
                    child: FocusTraversalOrder(
                      order: const NumericFocusOrder(1),
                      child: TextField(
                        focusNode: _searchFocusNode,
                        controller: _searchController,
                        decoration: InputDecoration(
                          hintText: 'Search movies…',
                          prefixIcon: const Icon(Icons.search),
                          filled: true,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(8),
                            borderSide: BorderSide.none,
                          ),
                        ),
                        onChanged: (value) {
                          if (_syncingSearchFromRemote) return;
                          setState(() => _query = value);
                          _broadcastScreenState();
                        },
                        onSubmitted: (_) => _focusFirstGridItem(),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FocusTraversalOrder(
                    order: const NumericFocusOrder(2),
                    child: Focus(
                      canRequestFocus: false,
                      skipTraversal: true,
                      onKeyEvent: _handleFilterButtonKey,
                      child: IconButton(
                        focusNode: _filterButtonFocusNode,
                        icon: const Icon(Icons.filter_list),
                        tooltip: 'Filter by genre',
                        style: IconButton.styleFrom(
                          backgroundColor: _selectedGenres.isNotEmpty
                              ? Theme.of(context).colorScheme.primaryContainer
                              : null,
                        ),
                        onPressed: _openGenreFilterDialog,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        body: FutureBuilder<List<Movie>>(
          future: _moviesFuture,
          builder: (context, snapshot) {
            if (snapshot.connectionState == ConnectionState.waiting) {
              return const Center(child: CircularProgressIndicator());
            }
            if (snapshot.hasError) {
              return _buildError(snapshot.error.toString());
            }

            final movies = _filtered;
            final filterSummary = _buildFilterSummary();

            if (movies.isEmpty) {
              return Column(
                children: [
                  filterSummary,
                  Expanded(
                    child: Center(
                      child: Text(
                        _buildEmptyMessage(),
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodyLarge,
                      ),
                    ),
                  ),
                ],
              );
            }

            final focusedIndex = _clampFocusIndex(
              _focusedTileIndex,
              movies.length,
            );

            return Column(
              children: [
                filterSummary,
                Expanded(
                  child: FocusTraversalOrder(
                    order: const NumericFocusOrder(3),
                    child: Focus(
                      focusNode: _gridFocusNode,
                      autofocus: true,
                      onKeyEvent: _handleGridKey,
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          _updateGridMetrics(constraints.maxWidth);
                          return GridView.builder(
                            controller: _gridScrollController,
                            padding: const EdgeInsets.all(_gridPadding),
                            gridDelegate:
                                const SliverGridDelegateWithMaxCrossAxisExtent(
                                  maxCrossAxisExtent: _gridMaxCrossAxisExtent,
                                  childAspectRatio: _gridChildAspectRatio,
                                  crossAxisSpacing: _gridCrossAxisSpacing,
                                  mainAxisSpacing: _gridMainAxisSpacing,
                                ),
                            itemCount: movies.length,
                            itemBuilder: (context, index) {
                              final movie = movies[index];
                              return _MovieTile(
                                movie: movie,
                                onTap: () => _openMovie(movie),
                                focused: _gridFocusNode.hasFocus &&
                                    index == focusedIndex,
                                onHoverChange: (hovering) =>
                                    _scheduleBackdropPrefetch(
                                      hovering ? movie : null,
                                    ),
                              );
                            },
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildFilterSummary() {
    if (_selectedGenres.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Text(
        'Showing movies in the following categories: ${_selectedGenres.join(', ')}',
        style: Theme.of(
          context,
        ).textTheme.bodyMedium?.copyWith(color: Colors.grey),
      ),
    );
  }

  String _buildEmptyMessage() {
    if (_allMovies.isEmpty) {
      return 'No movies yet. Drop files into the backend\'s movies folder.';
    }
    final hasQuery = _query.isNotEmpty;
    final hasGenres = _selectedGenres.isNotEmpty;
    final genresLabel = _selectedGenres.join(' or ');
    if (hasQuery && hasGenres) {
      return 'No movies match "$_query" in $genresLabel.';
    }
    if (hasGenres) {
      return 'No movies in $genresLabel.';
    }
    return 'No movies match "$_query".';
  }

  Widget _buildError(String message) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.error_outline, size: 48, color: Colors.redAccent),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Text(
              'Could not reach the backend:\n$message',
              textAlign: TextAlign.center,
            ),
          ),
          const SizedBox(height: 16),
          ElevatedButton(
            onPressed: () => setState(() => _moviesFuture = _load()),
            child: const Text('Retry'),
          ),
        ],
      ),
    );
  }
}

class _MovieTile extends StatelessWidget {
  final Movie movie;
  final VoidCallback onTap;
  final bool focused;
  final ValueChanged<bool>? onHoverChange;

  const _MovieTile({
    required this.movie,
    required this.onTap,
    this.focused = false,
    this.onHoverChange,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      onHover: onHoverChange,
      hoverColor: Colors.blueGrey.withValues(alpha: 0.12),
      // The whole grid is one keyboard-focusable region (see
      // MovieGridScreen's _gridFocusNode); arrow keys move `focused` between
      // tiles rather than each tile being its own Tab stop.
      canRequestFocus: false,
      borderRadius: BorderRadius.circular(8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(11),
                border: focused
                    ? Border.all(
                        color: Theme.of(context).colorScheme.primary,
                        width: 3,
                      )
                    : null,
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: AspectRatio(
                  aspectRatio: 2 / 3,
                  child: movie.posterUrl == null
                      ? PosterPlaceholder(title: movie.title)
                      : CachedPosterImage(
                          url: movie.posterUrl!,
                          fit: BoxFit.cover,
                          errorBuilder: (context, error, stackTrace) =>
                              PosterPlaceholder(title: movie.title),
                          loadingBuilder: (context, child, progress) {
                            if (progress == null) return child;
                            return const Center(
                              child: CircularProgressIndicator(),
                            );
                          },
                        ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            movie.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.titleSmall,
          ),
          if (movie.year != null)
            Text(
              '${movie.year}',
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: Colors.grey),
            ),
        ],
      ),
    );
  }
}

/// Dialog prompting for the admin password. Pops `true` once the backend
/// confirms it's correct, `false`/`null` on cancel.
class _AdminPasswordDialog extends StatefulWidget {
  final ApiService api;

  const _AdminPasswordDialog({required this.api});

  @override
  State<_AdminPasswordDialog> createState() => _AdminPasswordDialogState();
}

class _AdminPasswordDialogState extends State<_AdminPasswordDialog> {
  final _passwordController = TextEditingController();
  final _formKey = GlobalKey<FormState>();

  bool _submitting = false;
  String? _error;

  @override
  void dispose() {
    _passwordController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) return;

    setState(() {
      _submitting = true;
      _error = null;
    });

    try {
      final correct = await widget.api.checkAdminPassword(
        _passwordController.text,
      );
      if (!mounted) return;
      if (correct) {
        Navigator.of(context).pop(true);
      } else {
        setState(() {
          _submitting = false;
          _error = 'Incorrect password';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _submitting = false;
          _error = e.toString().replaceFirst('Exception: ', '');
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Enter admin mode'),
      content: Form(
        key: _formKey,
        child: SizedBox(
          width: 320,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextFormField(
                controller: _passwordController,
                enabled: !_submitting,
                autofocus: true,
                obscureText: true,
                decoration: const InputDecoration(labelText: 'Admin password'),
                textInputAction: TextInputAction.done,
                onFieldSubmitted: (_) => _submit(),
                validator: (value) => (value == null || value.isEmpty)
                    ? 'Password is required'
                    : null,
              ),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(_error!, style: const TextStyle(color: Colors.redAccent)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _submitting
              ? null
              : () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _submitting ? null : _submit,
          child: _submitting
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Unlock'),
        ),
      ],
    );
  }
}

/// Displays the backend-generated pairing code for linking the "Pigflix
/// Remote" companion app, and auto-closes as soon as
/// [RemoteControlService.isPaired] flips true. Unlike [_AdminPasswordDialog]
/// there's nothing to submit here — the phone does the submitting — so this
/// widget only ever displays state pushed in over the socket.
class _RemotePairingDialog extends StatefulWidget {
  const _RemotePairingDialog();

  @override
  State<_RemotePairingDialog> createState() => _RemotePairingDialogState();
}

class _RemotePairingDialogState extends State<_RemotePairingDialog> {
  // A pairing-code request can go unanswered forever if the display's own
  // websocket connection happens to be down at that moment (RemoteControl-
  // Service._send silently no-ops on a null channel) — without this, the
  // dialog would just sit on "Generating code…" with no indication
  // anything's wrong. If no code has shown up after a few seconds, offer a
  // manual retry instead of waiting indefinitely.
  Timer? _timeoutTimer;
  bool _timedOut = false;

  @override
  void initState() {
    super.initState();
    RemoteControlService.instance.isPaired.addListener(_onPairedChange);
    RemoteControlService.instance.pairingCode.addListener(_onCodeChange);
    // Pairing can complete before this dialog's first frame renders (e.g.
    // frame scheduling briefly stalls, or the phone finishes pairing
    // unusually fast) — in which case isPaired flips true *before* the
    // listener above is attached, and since a ValueNotifier only notifies
    // on a change, no event ever arrives for a transition that already
    // happened, leaving the dialog stuck open forever. Explicitly check
    // the already-true case once mounted, rather than only reacting to
    // future changes.
    WidgetsBinding.instance.addPostFrameCallback((_) => _onPairedChange());
    _startTimeout();
  }

  @override
  void dispose() {
    _timeoutTimer?.cancel();
    RemoteControlService.instance.isPaired.removeListener(_onPairedChange);
    RemoteControlService.instance.pairingCode.removeListener(_onCodeChange);
    super.dispose();
  }

  void _onPairedChange() {
    if (RemoteControlService.instance.isPaired.value && mounted) {
      Navigator.of(context).pop();
    }
  }

  void _onCodeChange() {
    // A code showed up after all — drop any pending timeout so it doesn't
    // flip _timedOut once it fires for a request that actually succeeded.
    if (RemoteControlService.instance.pairingCode.value != null) {
      _timeoutTimer?.cancel();
    }
  }

  void _startTimeout() {
    _timeoutTimer?.cancel();
    _timeoutTimer = Timer(const Duration(seconds: 8), () {
      if (mounted && RemoteControlService.instance.pairingCode.value == null) {
        setState(() => _timedOut = true);
      }
    });
  }

  void _retry() {
    setState(() => _timedOut = false);
    RemoteControlService.instance.requestPairingCode();
    _startTimeout();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Pair remote control'),
      content: SizedBox(
        width: 280,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Server: ${lanServerAddress ?? backendHostPort}',
              style: Theme.of(
                context,
              ).textTheme.bodyMedium?.copyWith(color: Colors.grey),
            ),
            const SizedBox(height: 16),
            ValueListenableBuilder<String?>(
              valueListenable: RemoteControlService.instance.pairingCode,
              builder: (context, code, _) {
                if (code == null) {
                  if (_timedOut) {
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.error_outline,
                          color: Colors.redAccent,
                          size: 32,
                        ),
                        const SizedBox(height: 12),
                        const Text(
                          "Couldn't reach the backend to generate a "
                          'pairing code.',
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 16),
                        FilledButton(
                          onPressed: _retry,
                          child: const Text('Retry'),
                        ),
                      ],
                    );
                  }
                  return const Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      CircularProgressIndicator(),
                      SizedBox(height: 16),
                      Text('Generating code…'),
                    ],
                  );
                }
                final address = lanServerAddress ?? backendHostPort;
                final qrData = Uri(
                  scheme: 'pigflix',
                  host: 'pair',
                  queryParameters: {'host': address, 'code': code},
                ).toString();
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: QrImageView(
                        data: qrData,
                        size: 180,
                        padding: EdgeInsets.zero,
                      ),
                    ),
                    const SizedBox(height: 16),
                    const Text(
                      'Scan with the Pigflix Remote app',
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      code,
                      style: const TextStyle(
                        fontSize: 28,
                        fontWeight: FontWeight.bold,
                        letterSpacing: 4,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Or enter this code manually',
                      textAlign: TextAlign.center,
                      style: Theme.of(
                        context,
                      ).textTheme.bodySmall?.copyWith(color: Colors.grey),
                    ),
                    const SizedBox(height: 20),
                    const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        SizedBox(width: 12),
                        Text('Waiting for phone…'),
                      ],
                    ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}

/// Lets the user check as many genres as they like, then confirms with
/// "OK" (returning the checked set) or resets with "Clear filters"
/// (returning an empty set) — both close the dialog and apply a result
/// (the caller also resets grid keyboard focus for either one). Dismissing
/// any other way (barrier tap, Esc/back) returns `null`, which the caller
/// treats as "no change."
class _GenreFilterDialog extends StatefulWidget {
  final List<String> availableGenres;
  final Set<String> initiallySelected;

  const _GenreFilterDialog({
    required this.availableGenres,
    required this.initiallySelected,
  });

  @override
  State<_GenreFilterDialog> createState() => _GenreFilterDialogState();
}

class _GenreFilterDialogState extends State<_GenreFilterDialog> {
  late final Set<String> _draft = {...widget.initiallySelected};

  // One FocusNode per keyboard stop: a genre checkbox for each entry in
  // availableGenres, followed by "Clear filters" then "OK". Real,
  // individually-addressable nodes (rather than one shared node + a manual
  // "focused index" like the grid's tiles use) since CheckboxListTile/
  // TextButton/FilledButton are already properly focusable widgets with
  // their own native focus visuals and Space/Enter activation — arrow-key
  // navigation just needs to move real focus between them.
  late final List<FocusNode> _focusNodes = List.generate(
    widget.availableGenres.length + 2,
    (i) => FocusNode(debugLabel: 'genre filter item $i'),
  );

  int get _genreCount => widget.availableGenres.length;
  int get _clearIndex => _genreCount;
  int get _okIndex => _genreCount + 1;

  @override
  void dispose() {
    for (final node in _focusNodes) {
      node.dispose();
    }
    super.dispose();
  }

  void _focusIndex(int index) {
    if (index < 0 || index >= _focusNodes.length) return;
    final node = _focusNodes[index];
    node.requestFocus();
    // Keeps the newly-focused genre scrolled into view when there are more
    // genres than fit in the dialog's fixed-height list.
    final nodeContext = node.context;
    if (nodeContext != null) {
      Scrollable.ensureVisible(
        nodeContext,
        duration: const Duration(milliseconds: 150),
        curve: Curves.easeOut,
      );
    }
  }

  KeyEventResult _handleGenreKey(int index, FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowDown:
        _focusIndex(index + 1 < _genreCount ? index + 1 : _clearIndex);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowUp:
        if (index > 0) _focusIndex(index - 1);
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  KeyEventResult _handleClearKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowRight:
        _focusIndex(_okIndex);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowUp:
        if (_genreCount > 0) _focusIndex(_genreCount - 1);
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  KeyEventResult _handleOkKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowLeft:
        _focusIndex(_clearIndex);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowUp:
        if (_genreCount > 0) _focusIndex(_genreCount - 1);
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      title: const Text('Filter by genre'),
      content: SizedBox(
        width: 320,
        child: widget.availableGenres.isEmpty
            ? const Text('No genres available yet.')
            : SizedBox(
                height: 320,
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final (i, genre) in widget.availableGenres.indexed)
                      Focus(
                        canRequestFocus: false,
                        skipTraversal: true,
                        onKeyEvent: (node, event) =>
                            _handleGenreKey(i, node, event),
                        child: CheckboxListTile(
                          focusNode: _focusNodes[i],
                          autofocus: i == 0,
                          title: Text(genre),
                          value: _draft.contains(genre),
                          controlAffinity: ListTileControlAffinity.leading,
                          onChanged: (checked) {
                            setState(() {
                              if (checked ?? false) {
                                _draft.add(genre);
                              } else {
                                _draft.remove(genre);
                              }
                            });
                          },
                        ),
                      ),
                  ],
                ),
              ),
      ),
      actions: [
        Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: _handleClearKey,
          child: TextButton(
            focusNode: _focusNodes[_clearIndex],
            autofocus: _genreCount == 0,
            onPressed: () => Navigator.of(context).pop(<String>{}),
            child: const Text('Clear filters'),
          ),
        ),
        Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: _handleOkKey,
          child: FilledButton(
            focusNode: _focusNodes[_okIndex],
            onPressed: () => Navigator.of(context).pop(_draft),
            child: const Text('OK'),
          ),
        ),
      ],
    );
  }
}
