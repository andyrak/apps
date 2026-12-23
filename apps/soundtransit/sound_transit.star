"""
Applet: Sound Transit
Summary: Seattle light rail times
Description: Shows upcoming arrivals at up to 2 different stations in Sound Transit's Link light rail system in Seattle.
Author: Jon Janzen
"""

load("animation.star", "animation")
load("encoding/json.star", "json")
load("http.star", "http")
load("render.star", "render")
load("schema.star", "schema")
load("time.star", "time")

# Some TidByt APIs require strings, but we want to use `None` values.
# ref `none_str_to_none_val`
NONE_STR = "__NONE__"

# The original author lived in Capitol Hill at the time of writing:
STATION1_DEFAULT = "40_99603"  # Capitol Hill N
STATION2_DEFAULT = "40_99610"  # Capitol Hill S
SHOULD_SCROLL_DEFAULT = True

# The screen is two 15px station rows around a 2px divider, which is the only
# split of 32px that leaves both rows the same. Everything in a row keeps a
# 1px margin: the badge fills the other 13px, and the headsign and times sit
# level with its top and bottom.
ROW_MARGIN = 1
DIVIDER_HEIGHT = 2
DIVIDER_COLOR = "#444"

# The route's letter or number in its coloured circle. Digits and capitals in
# 6x10 are drawn 5px by 7px, both odd like the circle, so they centre exactly.
BADGE_DIAMETER = 13
BADGE_FONT = "6x10"
BADGE_GLYPH_WIDTH = 5
BADGE_GLYPH_HEIGHT = 7

# The headsign and the arrival times share the space right of the badge.
TEXT_WIDTH = 64 - BADGE_DIAMETER - 3 * ROW_MARGIN  # margins: left, after the badge, right
HEADSIGN_FONT = "CG-pixel-4x5-mono"
TIMES_FONT = "tom-thumb"  # CG-pixel-3x5-mono is as small, but its 8 is hard to read
TIMES_COLOR = "#B84"
TEXT_GAP = 3  # between the two 5px lines, which makes them as tall as the badge
MAX_TIMES = 4  # upcoming arrivals per direction; fewer are shown if they do not fit

# A headsign too long for that space waits, scrolls until its end is in view,
# waits again and starts over. The times never scroll.
SCROLL_FRAME_MS = 50
SCROLL_HOLD_FRAMES = 30  # 1.5s at each end

# With scrolling off, headsigns are cut to what fits and frames stay up longer.
STATIC_HEADSIGN_CHARS = 9
STATIC_FRAME_MS = 5 * 1000

# Cache next arrival information for a minute:
CACHE_TIMETABLE_SECONDS = 60

OBA_URL = "https://api.pugetsound.onebusaway.org/api/where/"
SOUND_TRANSIT_AGENCY = "40"
LIGHT_RAIL_TYPE = 0  # GTFS route_type; Sounder is 2 and ST Express is 3

# Cache route information (which stops exist, etc) for one day:
CACHE_ROUTE_SECONDS = 60 * 60 * 24

def none_str_to_none_val(maybe_none_str):
    if maybe_none_str == NONE_STR:
        return None
    return maybe_none_str

def station_id(config, key, default):
    # A Typeahead stores its pick as JSON, {"display": ..., "value": ...}. A
    # bare stop ID is what the defaults are, and what older configs may hold.
    raw = config.get(key)
    if not raw:
        return default
    if raw.startswith("{"):
        raw = json.decode(raw).get("value", "")
    return none_str_to_none_val(raw) or None

def oba_get(path, config):
    # Returns the response's data block, or None when OneBusAway refuses.
    response = http.get(
        OBA_URL + path + ".json?key=" + get_api_token(config) + "&includePolylines=false",
        ttl_seconds = CACHE_ROUTE_SECONDS,
    )
    if response.status_code != 200 or not response.body():
        print("Could not access OBA for " + path + ". HTTP Status: " + str(response.status_code))
        return None
    return json.decode(response.body()).get("data")

def link_platforms(config):
    # Every Link platform as {stop ID: struct(name, code, towards)}, where
    # towards lists the termini its trains run to. OneBusAway cannot search
    # stops by name, so the picker filters this list instead.
    routes = oba_get("routes-for-agency/" + SOUND_TRANSIT_AGENCY, config)
    if routes == None:
        return {}

    platforms = {}
    for route in routes.get("list", []):
        if route.get("type") != LIGHT_RAIL_TYPE:
            continue
        data = oba_get("stops-for-route/" + route["id"], config)
        if data == None:
            continue
        stops = {stop["id"]: stop for stop in data["references"]["stops"]}
        for grouping in data["entry"].get("stopGroupings", []):
            for group in grouping.get("stopGroups", []):
                terminus = group["name"]["name"]
                for stop_id in group["stopIds"]:
                    stop = stops.get(stop_id)
                    if stop == None:
                        continue
                    if stop_id not in platforms:
                        platforms[stop_id] = struct(name = stop["name"], code = stop.get("code", ""), towards = [])
                    towards = platforms[stop_id].towards
                    if terminus != stop["name"] and terminus not in towards:
                        towards.append(terminus)
    return platforms

def search_stations(pattern, config):
    pattern = pattern.strip().lower()
    if not pattern:
        return []

    # Both platforms of a station share its name, so the label says where the
    # trains go. A terminus has two platforms serving the same direction; those
    # are told apart by platform code.
    labels = {}
    for stop_id, platform in link_platforms(config).items():
        if pattern not in platform.name.lower():
            continue
        label = platform.name
        if len(platform.towards) > 0:
            label += " to " + " / ".join(sorted(platform.towards))
        labels.setdefault(label, []).append((platform.code, stop_id))

    options = []
    for label in sorted(labels.keys()):
        matches = sorted(labels[label])
        for code, stop_id in matches:
            display = label if len(matches) == 1 else "%s (%s)" % (label, code)
            options.append(schema.Option(display = display, value = stop_id))
    return options

now = time.now().unix

def get_api_token(config):
    # "OBAKEY" API key seems to work, but only use this as fallback
    return config.get("oba_api_key") or "OBAKEY"

def get_stop_data(stop_id, config):
    rep = http.get(OBA_URL + "schedule-for-stop/" + stop_id + ".json?key=" + get_api_token(config), ttl_seconds = CACHE_TIMETABLE_SECONDS)
    if rep.status_code != 200:
        fail("Could not access OBA")
    rep = rep.body()
    data = json.decode(rep)["data"]

    routes = {route["id"]: route for route in data["references"]["routes"]}

    result_data = []

    for route_schedule in data["entry"]["stopRouteSchedules"]:
        route = routes[route_schedule["routeId"]]

        for direction_schedule in route_schedule["stopRouteDirectionSchedules"]:
            next_stop_times = []
            for stop_time in direction_schedule["scheduleStopTimes"]:
                arrival_time_from_now = int((stop_time["arrivalTime"] / 1000 - now) / 60)

                if arrival_time_from_now < 0:
                    continue

                next_stop_times.append(str(arrival_time_from_now))

                if len(next_stop_times) >= MAX_TIMES:
                    break

            result_data.append(
                struct(
                    route = struct(
                        color = "#" + route["color"] if len(route["color"]) > 0 else "#000",
                        name = route["shortName"][0],
                    ),
                    headsign = direction_schedule["tripHeadsign"],
                    times = next_stop_times,
                ),
            )

    return result_data

def route_badge(name, color):
    # A circle centres its child's box, not what is drawn in it, and a glyph
    # does not fill its box: there is an empty row above it and an empty
    # column to its right. So the glyph is placed by its drawn size instead.
    return render.Stack(children = [
        render.Circle(color = color, diameter = BADGE_DIAMETER),
        render.Padding(
            pad = ((BADGE_DIAMETER - BADGE_GLYPH_WIDTH) // 2, (BADGE_DIAMETER - BADGE_GLYPH_HEIGHT) // 2 - 1, 0, 0),
            child = render.Text(name, font = BADGE_FONT),
        ),
    ])

def drawn_width(text):
    # Every glyph ends in an empty column, which the last one does not need.
    return max(text.size()[0] - 1, 0)

def fit_times(times, width):
    # As many whole times as fit, so that none is cut off part-way.
    fitted = ""
    for t in times:
        longer = fitted + "," + t if fitted else t
        if drawn_width(render.Text(longer, font = TIMES_FONT)) > width:
            break
        fitted = longer
    return fitted

def scroller(text, cycle):
    # Holds the text still, scrolls it left just far enough to bring its end
    # into view, then holds again until the cycle is over. Text that fits does
    # not move, but still lasts the whole cycle: a Sequence shows each child
    # for its own frame count, and the rows have to change together.
    overflow = max(drawn_width(text) - TEXT_WIDTH, 0)
    still = [animation.Translate(0, 0)]
    scrolled = [animation.Translate(-overflow, 0)]
    return animation.Transformation(
        child = text,
        width = TEXT_WIDTH,
        height = text.size()[1],
        duration = cycle,
        keyframes = [
            animation.Keyframe(percentage = 0.0, transforms = still),
            animation.Keyframe(percentage = SCROLL_HOLD_FRAMES / cycle, transforms = still),
            animation.Keyframe(percentage = (SCROLL_HOLD_FRAMES + overflow) / cycle, transforms = scrolled),
            animation.Keyframe(percentage = 1.0, transforms = scrolled),
        ],
    )

def show_stops(stop_id1, stop_id2, scroll, config):
    stop1_data = get_stop_data(stop_id1, config) if stop_id1 != None else []
    stop2_data = get_stop_data(stop_id2, config) if stop_id2 != None else []

    # Each route at a station is a (headsign, times) pair of text widgets.
    stations = []
    widest = 0
    for stop_data in [stop1_data, stop2_data]:
        texts = []
        for stop in stop_data:
            headsign = stop.headsign if scroll else stop.headsign[:STATIC_HEADSIGN_CHARS]
            pair = (
                render.Text(headsign, font = HEADSIGN_FONT),
                render.Text(fit_times(stop.times, TEXT_WIDTH), font = TIMES_FONT, color = TIMES_COLOR),
            )
            widest = max(widest, drawn_width(pair[0]))
            texts.append(pair)
        stations.append(texts)

    # One cycle for every row, long enough for the longest headsign to finish.
    cycle = 2 * SCROLL_HOLD_FRAMES + max(widest - TEXT_WIDTH, 0)
    route_count = max(len(stop1_data), len(stop2_data))

    sequence_children = []
    for stop_data, texts in zip([stop1_data, stop2_data], stations):
        stop_row = []
        for stop, pair in zip(stop_data, texts):
            headsign, times = pair
            if scroll:
                headsign = scroller(headsign, cycle)
            stop_row.append(render.Row(
                children = [
                    render.Padding(
                        child = route_badge(stop.route.name, stop.route.color),
                        pad = ROW_MARGIN,
                    ),
                    render.Padding(
                        child = render.Column(
                            children = [
                                headsign,
                                render.Box(width = 1, height = TEXT_GAP),
                                times,
                            ],
                        ),
                        pad = (0, ROW_MARGIN, 0, 0),
                    ),
                ],
            ))

        if len(stop_row) < route_count and len(stop_row) >= 1:
            stop_row.append(stop_row[-1])

        sequence_children.append(render.Sequence(children = stop_row))

    return render.Column(children = [
        sequence_children[0],
        render.Box(color = DIVIDER_COLOR, height = DIVIDER_HEIGHT),
        sequence_children[1],
    ])

def main(config):
    scroll_names = config.bool("scroll_names", SHOULD_SCROLL_DEFAULT)
    station1 = station_id(config, "station1", STATION1_DEFAULT)
    station2 = station_id(config, "station2", STATION2_DEFAULT)

    # Scrolling needs many frames at a short delay. Without it, and in widget
    # mode, each route at a station is one still frame shown for a while.
    scroll = scroll_names and not config.bool("$widget")

    return render.Root(
        child = show_stops(station1, station2, scroll, config),
        delay = SCROLL_FRAME_MS if scroll else STATIC_FRAME_MS,
    )

def get_schema():
    return schema.Schema(
        version = "1",
        fields = [
            schema.Typeahead(
                id = "station1",
                name = "Top station",
                desc = "The first station to show",
                icon = "arrowUp",
                handler = search_stations,
            ),
            schema.Typeahead(
                id = "station2",
                name = "Bottom station",
                desc = "The second station to show",
                icon = "arrowDown",
                handler = search_stations,
            ),
            schema.Toggle(
                id = "scroll_names",
                name = "Scroll names",
                desc = "Scroll the stop names if they're too long to fit on screen",
                icon = "scissors",
                default = SHOULD_SCROLL_DEFAULT,
            ),
            schema.Text(
                id = "oba_api_key",
                name = "OBA API Key",
                desc = "An OBA API key to access the OBA API.",
                icon = "key",
                secret = True,
            ),
        ],
    )
