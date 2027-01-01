/// 返回键单一仲裁的纯决策（#8/#16）：一次系统返回只退一层。
/// 层序：边栏 > 在线（搜索/退在线由在线页内部再分一层）
/// > 曲库搜索下钻 > 曲库搜索 > 曲库下钻 > 交系统默认。
/// 抽成纯函数是为了能全组合脚本测试，不靠真机逐项点按。
enum BackLayer {
  drawer,
  online,
  searchDrill,
  search,
  libraryDrill,
  none,
}

BackLayer decideBackLayer({
  required bool drawerOpen,
  required bool onlineOpen,
  required bool searchOpen,
  required bool searchDrillOpen,
  required bool libraryDrillOpen,
}) {
  if (drawerOpen) return BackLayer.drawer;
  if (onlineOpen) return BackLayer.online;
  if (searchOpen && searchDrillOpen) return BackLayer.searchDrill;
  if (searchOpen) return BackLayer.search;
  if (libraryDrillOpen) return BackLayer.libraryDrill;
  return BackLayer.none;
}

/// 在线页内部再分一层：搜索开着先退搜索，否则退在线。
enum OnlineBackLayer { search, exitOnline }

OnlineBackLayer decideOnlineBackLayer({required bool searchOpen}) =>
    searchOpen ? OnlineBackLayer.search : OnlineBackLayer.exitOnline;
