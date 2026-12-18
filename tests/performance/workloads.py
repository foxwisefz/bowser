"""Smallest independently runnable groups for reverse-order confirmation."""

GROUPS = {
    'startup': ('startup_shell_ready_ms', 'startup_browser_1_tabs_ms', 'startup_browser_100_tabs_ms'),
    'backend': ('startup_backend_ready_ms', 'backend_upgrade_total_ms', 'backend_upgrade_pause_ms'),
    'offline': ('offline_upgrade_backup_apply_ms',),
    'testNewTabAndManyDeferredTabs': ('new_tab_ms', 'restore_100_tabs_ms', 'host_rss_100_tabs_mb'),
    'testNavigationCacheAndDeferredActivation': ('fresh_profile_first_content_ms',
                                                 'cold_navigation_first_content_ms',
                                                 'cached_tab_first_content_ms'),
    'testLoadedSwitchAndSleepingTabResume': ('loaded_tab_switch_ms', 'sleeping_tab_mount_ms',
                                             'sleeping_tab_first_content_ms'),
    'testOmnibarAndScrollFrames': ('omnibar_query_1000_tabs_ms', 'scroll_frame_interval_ms'),
    'testNativeToolbarUpgrade': ('native_toolbar_first_adopt_ms', 'native_toolbar_adopt_ms',
                                 'native_toolbar_upgrade_ms'),
}


def groups_for(metrics):
    groups = [group for group, names in GROUPS.items() if metrics.intersection(names)]
    if not groups or metrics.difference(*(GROUPS[group] for group in groups)):
        raise ValueError('Missing workload for confirmation')
    return groups


def select(budgets, groups):
    if not groups:
        return budgets
    return {name: budgets[name] for group in groups for name in GROUPS[group]}
