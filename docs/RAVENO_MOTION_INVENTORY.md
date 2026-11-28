# Raveno motion inventory for Hetha Admin

Reference: https://demo.codeandchill.store/raveno/#/overview  
Inspected: 28 November 2026. This is an interaction inventory, not an implementation request. Durations below are visual estimates; the demo's source timing was not measured.

## Shared motion across pages

| Trigger | Observed behavior | Suggested Hetha location |
| --- | --- | --- |
| Sidebar navigation | The selected row changes immediately. The old main content briefly fades away; the new page fades in with a slight upward movement. Sidebar and top bar stay fixed. Rapid clicks can overlap the exit and entry states. | Existing `AdminSidebar.tsx` and `app/admin/template.tsx`; refine only if the current transition needs more of the reference's staged feel. |
| Main page heading | Letters are separate elements and reveal in a short stagger; the heading arrives before the content beneath it. | Shared admin page header component, if consistent on all admin routes. |
| Page sections and cards | Content appears progressively down the page, with fade and small vertical movement. Dashboard charts and lower cards are later than the greeting and top metrics. | Dashboard and data-heavy admin pages. |
| Sidebar hover/selection | Hover changes row background and icon/text emphasis smoothly. Active state is a dark rounded pill, with selection moving between rows. | Hetha already has a 200 ms sliding green pill and hover transitions in `components/admin/AdminSidebar.tsx`. |
| Top-bar popovers | Search opens a centered command dialog; notifications and New open anchored overlays. These appear over the current page rather than navigating away. | Admin search/quick actions and notification menus, if added later. |
| Section tabs | Under the page title, tabs switch the body content while the page shell and title remain. Active tab styling changes smoothly. | Reviews, products, customers, subscriptions, daily operations. |
| Filters, sort, search | Pressed pills change state immediately; result rows/cards update in place. Search narrows results without a full page transition. | Existing admin list pages. |
| Cards and rows | Hover adds subtle emphasis (background, shadow, or border); clickable rows/cards retain the same layout until navigation. | Reusable card/table styles. |
| Theme switch | Light/dark colors transition across the shell and cards. | Admin appearance setting, if desired. |

## Page-specific interactions checked

| Page/routes checked | Motion and interaction notes |
| --- | --- |
| Overview | Reputation chart draws/reveals with the top card. Star-mix bars and lower dashboard modules appear in sequence. Four metric tiles act as chart selectors; toggling one swaps the chart data. |
| Insights: Ratings, Volume, Response | Tabs replace charts and metrics in place. Charts reveal their lines/bars; Volume's comparison pills switch the chart series. Trade dropdown changes the rating view. |
| Reviews: To reply, Flagged, Answered | Tab selection replaces the list. Star and sort pills update the rows in place. Selecting a review opens its detail pane alongside the list, with reply controls and suggested reply buttons. |
| Pros: Directory, Onboarding | Directory filters update cards in place. Onboarding uses stage columns; each card has a document action. Pro links open detail routes. |
| Clients | Summary metrics lead into a searchable, sortable table. Status pills change the visible rows. |
| Documents: Library, Verification | Folder buttons filter tiles; Tiles/List switches layout in place. Per-file action menus are anchored to tiles. Verification switches to a decision table. |
| Inbox | Choosing a conversation changes the right-hand thread pane while the conversation list remains. Search and client/pro pills filter the list. |
| Settings: Profile, Team, Review rules, Notifications, Data | Tabs replace the settings panel. Switches, segmented deadline/theme controls, and stepper buttons change state directly. |
| Help | FAQ answers expand/collapse under each question. Search narrows the answers. |

## Overlay and detail behaviors

- Search button opens a command palette with a focused combobox, grouped suggestions, keyboard selection, and Escape dismissal.
- Notification bell opens a compact anchored list with unread items and a settings link.
- New button exposes quick actions in a small anchored menu.
- Review detail and inbox conversation keep the list visible while the selected detail changes.
- Form actions, document menus, and invitation actions use dialogs or small overlays rather than replacing the surrounding page.

## Hetha implementation starting point

Hetha already uses `app/admin/template.tsx` plus `.admin-page-enter` in `app/globals.css` for a 180 ms fade/upward slide. The admin sidebar also has a 200 ms sliding active pill, immediate pending selection, and reduced-motion handling. The highest-value additions later are staggered page content, heading reveal, tab-body transitions, chart reveals, and consistent popover/dialog entry motion. Keep motion restrained on operational tables, and preserve `prefers-reduced-motion` support.

## Scope and confidence

I checked the nine primary sidebar pages and the visible secondary tabs listed above, including representative detail and overlay states. The site is a live demo with changing sample values; this document describes motion patterns, not its data. Exact easing curves and durations require source/CSS inspection or frame measurement before copying them precisely.
