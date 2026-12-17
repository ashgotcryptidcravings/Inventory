import SwiftUI

// ============================================================================
//  CLASSIFICATION CATALOG — edit freely.
//
//  • Every symbol is a placeholder: `.todo("suggested.symbol")`.
//    Replace it with `.sf("your.symbol")` (any SF Symbol name; browse them in
//    Apple's free SF Symbols app). Unknown names show a dashed "?" instead of
//    breaking anything.
//    Set `Glyph.showSuggestionsForPlaceholders = false` (Taxonomy.swift) to see
//    which ones you haven't replaced yet.
//  • A node's symbol shows top-right on the item's tile. Children without a
//    symbol use their parent's.
//  • Choice fields with `badge: true` show the chosen option's symbol
//    bottom-left on the tile (e.g. Indica / Sativa). `tint:` sets its colour.
//  • Fields are inherited: a Cartridge gets Cannabis's Strain/Genre/THC fields.
//  • `label:` lists the field ids printed on that classification's labels
//    ("brand" = the item's Brand / Manufacturer). Children inherit it.
//  • `inherits:` limits which fields come from the levels above ([] = none).
//    Use it where a branch is a different kind of thing than its parent.
//    Values saved under fields that no longer apply stay with the item.
//  • Brand isn't a field here: every item has a built-in Brand / Manufacturer.
//  • Ids (field ids, option ids) and node names are what's saved with items:
//    renaming a node or a field id later detaches existing items from it.
// ============================================================================

enum TaxonomyCatalog {
    // MARK: Shared fields

    static let model = T.text("model", "Model", "e.g. A2849")
    static let serial = T.text("serial", "Serial Number")
    static let color = T.text("color", "Color")
    static let size = T.text("size", "Size", "e.g. M, 10, 32x30")
    static let material = T.text("material", "Material")
    static let flavor = T.text("flavor", "Flavor")
    static let scent = T.text("scent", "Scent")
    static let netAmount = T.text("amount", "Net Amount", "e.g. 12 oz, 500 ml, 1 g")
    static let expires = T.date("expires", "Expires")
    static let purchased = T.date("purchased", "Purchased")
    static let warranty = T.date("warranty", "Warranty Until")
    static let location = T.text("location", "Storage Location", "e.g. Garage shelf B")
    static let allergens = T.text("allergens", "Allergens", "e.g. peanuts, dairy")
    static let calories = T.number("calories", "Calories", unit: "kcal")
    static let abv = T.number("abv", "ABV", unit: "%")
    static let caffeine = T.number("caffeine", "Caffeine", unit: "mg")
    static let strength = T.text("strength", "Strength", "e.g. 200 mg")
    static let activeIngredient = T.text("active", "Active Ingredient")
    static let capacity = T.text("capacity", "Capacity / Storage", "e.g. 256 GB")
    static let year = T.number("year", "Year")
    static let isbn = T.text("isbn", "ISBN")
    static let author = T.text("author", "Author / Artist")

    static let condition = T.choice("condition", "Condition", [
        T.option("new", "New", .todo("sparkles"), tint: .green),
        T.option("like-new", "Like New", .todo("star.fill"), tint: .mint),
        T.option("good", "Good", .todo("hand.thumbsup.fill"), tint: .blue),
        T.option("fair", "Fair", .todo("hand.raised.fill"), tint: .yellow),
        T.option("poor", "Poor", .todo("exclamationmark.triangle.fill"), tint: .orange),
        T.option("for-parts", "For Parts / Broken", .todo("wrench.and.screwdriver.fill"), tint: .red),
    ])

    static let diet = T.choice("diet", "Dietary", badge: true, [
        T.option("none", "None"),
        T.option("vegan", "Vegan", .todo("leaf.fill"), tint: .green),
        T.option("vegetarian", "Vegetarian", .todo("leaf.fill"), tint: .green),
        T.option("gluten-free", "Gluten-Free", .todo("checkmark.seal.fill"), tint: .orange),
        T.option("keto", "Keto", .todo("flame.fill"), tint: .red),
        T.option("sugar-free", "Sugar-Free", .todo("cube.fill"), tint: .blue),
        T.option("organic", "Organic", .todo("leaf.circle.fill"), tint: .green),
        T.option("halal", "Halal", .todo("moon.stars.fill"), tint: .teal),
        T.option("kosher", "Kosher", .todo("star.circle.fill"), tint: .indigo),
    ])

    // MARK: Battery fields

    static let batteryCapacity = T.text("battery-capacity", "Battery Capacity", "e.g. 650 mAh")
    static let batterySize = T.text("battery-size", "Battery Size", "e.g. AA, 18650")
    static let voltage = T.text("voltage", "Voltage", "e.g. 3.7 V")
    static let connector = T.text("connector", "Connector", "e.g. 510, USB-C")
    static let chemistry = T.choice("chemistry", "Chemistry", [
        T.option("li-ion", "Lithium-Ion"), T.option("lipo", "Lithium Polymer"), T.option("lifepo4", "LiFePO₄"),
        T.option("nimh", "NiMH"), T.option("nicd", "NiCd"), T.option("alkaline", "Alkaline"),
        T.option("lithium", "Lithium (non-rechargeable)"), T.option("lead-acid", "Lead-Acid"),
    ])
    static let rechargeable = T.choice("rechargeable", "Rechargeable", [T.option("yes", "Yes"), T.option("no", "No")])

    // MARK: Cannabis fields

    /// Strain genre — shown bottom-left on the tile.
    static let cannabisGenre = T.choice("genre", "Genre", badge: true, [
        T.option("indica", "Indica", .todo("moon.fill"), tint: .purple),
        T.option("sativa", "Sativa", .todo("sun.max.fill"), tint: .orange),
        T.option("hybrid", "Hybrid", .todo("circle.lefthalf.filled"), tint: .green),
        T.option("indica-hybrid", "Indica-Dominant Hybrid", .todo("moon.circle.fill"), tint: .indigo),
        T.option("sativa-hybrid", "Sativa-Dominant Hybrid", .todo("sun.haze.fill"), tint: .yellow),
        T.option("cbd", "CBD", .todo("cross.circle.fill"), tint: .teal),
        T.option("balanced", "1:1 THC:CBD", .todo("scalemass.fill"), tint: .mint),
    ])
    static let strain = T.text("strain", "Strain", "e.g. Blue Dream")
    static let thc = T.number("thc", "THC", unit: "%")
    static let cbd = T.number("cbd", "CBD", unit: "%")
    /// Terpenes reported in cannabis lab results (pick any number).
    static let terpenes = T.multi("terpenes", "Dominant Terpenes", [
        ("myrcene", "β-Myrcene"), ("limonene", "D-Limonene"), ("caryophyllene", "β-Caryophyllene"),
        ("linalool", "Linalool"), ("a-pinene", "α-Pinene"), ("b-pinene", "β-Pinene"),
        ("humulene", "α-Humulene"), ("terpinolene", "Terpinolene"), ("ocimene", "Ocimene"),
        ("bisabolol", "α-Bisabolol"), ("nerolidol", "Nerolidol"), ("valencene", "Valencene"),
        ("geraniol", "Geraniol"), ("eucalyptol", "Eucalyptol (1,8-Cineole)"), ("camphene", "Camphene"),
        ("borneol", "Borneol"), ("isoborneol", "Isoborneol"), ("terpineol", "α-Terpineol"),
        ("phellandrene", "Phellandrene"), ("carene", "Δ-3-Carene"), ("sabinene", "Sabinene"),
        ("sabinene-hydrate", "Sabinene Hydrate"), ("guaiol", "Guaiol"), ("fenchol", "Fenchol"),
        ("fenchone", "Fenchone"), ("isopulegol", "Isopulegol"), ("pulegone", "Pulegone"),
        ("phytol", "Phytol"), ("cedrene", "Cedrene"), ("cedrol", "Cedrol"), ("citronellol", "Citronellol"),
        ("farnesene", "Farnesene"), ("nerol", "Nerol"), ("menthol", "Menthol"), ("camphor", "Camphor"),
        ("cymene", "p-Cymene"), ("a-terpinene", "α-Terpinene"), ("g-terpinene", "γ-Terpinene"),
        ("thymol", "Thymol"), ("selinadiene", "Selinadiene"), ("eudesmol", "Eudesmol"),
        ("germacrene", "Germacrene"), ("elemene", "Elemene"), ("bergamotene", "Bergamotene"),
        ("caryophyllene-oxide", "Caryophyllene Oxide"), ("cadinene", "Cadinene"),
        ("geranyl-acetate", "Geranyl Acetate"), ("linalyl-acetate", "Linalyl Acetate"),
    ].map { T.option($0.0, $0.1) })
    static let cannabisWeight = T.text("weight", "Weight", "e.g. 1 g, 3.5 g")
    static let oilType = T.choice("oil", "Oil Type", [
        T.option("distillate", "Distillate"),
        T.option("live-resin", "Live Resin"),
        T.option("live-rosin", "Live Rosin"),
        T.option("full-spectrum", "Full Spectrum"),
        T.option("hash-rosin", "Hash Rosin"),
        T.option("infused-hash-rosin", "Infused Hash Rosin"),
        T.option("co2", "CO₂ Oil"),
        T.option("cured-resin", "Cured Resin"),
    ])
    static let hardware = T.choice("hardware", "Hardware", [
        T.option("510", "510 Thread"),
        T.option("pod", "Pod (proprietary)"),
        T.option("all-in-one", "All-in-One"),
    ])
    /// What an infused pre-roll is infused with.
    static let infusion = T.choice("infusion", "Infusion", [
        T.option("none", "None"),
        T.option("infused-hash-rosin", "Infused Hash Rosin"),
        T.option("hash-rosin", "Hash Rosin"),
        T.option("live-resin", "Live Resin"),
        T.option("live-rosin", "Live Rosin"),
        T.option("diamonds", "Diamonds"),
        T.option("distillate", "Distillate"),
        T.option("kief", "Kief"),
        T.option("hash", "Hash"),
    ])
    static let mgPerPiece = T.number("mg-piece", "THC per Piece", unit: "mg")
    static let pieces = T.number("pieces", "Pieces")

    // MARK: Nicotine fields

    static let nicotineStrength = T.number("nicotine", "Nicotine", unit: "mg")
    static let puffs = T.number("puffs", "Puffs")

    // MARK: Catalog

    static let roots: [TaxonomyNode] = [
        // ── Drugs & Medicine ────────────────────────────────────────────────
        T.node("Drugs & Medicine", .todo("pills.fill"), fields: [expires], [
            T.node("Cannabis", .todo("leaf.fill"),
                   fields: [strain, cannabisGenre, thc, cbd, terpenes, cannabisWeight],
                   label: ["strain", "genre", "weight", "brand"], [
                T.node("Flower", .todo("camera.macro")),
                T.node("Pre-Roll", .todo("smoke.fill"), fields: [T.number("count", "Count"), infusion]),
                T.node("Cartridge", .todo("drop.fill"), fields: [oilType, hardware]),
                T.node("Disposable Vape", .todo("bolt.batteryblock.fill"), fields: [oilType]),
                T.node("Pod", .todo("capsule.fill"), fields: [oilType]),
                T.node("Concentrate", .todo("drop.triangle.fill"), [
                    T.node("Wax / Badder"), T.node("Shatter"), T.node("Live Resin"),
                    T.node("Rosin"), T.node("Hash Rosin"), T.node("Infused Hash Rosin"), T.node("Diamonds / Sauce"), T.node("Hash"), T.node("Kief"),
                ]),
                T.node("Edible", .todo("gift.fill"), fields: [mgPerPiece, pieces, flavor], [
                    T.node("Gummies"), T.node("Chocolate"), T.node("Baked Goods"),
                    T.node("Mints / Hard Candy"),
                ]),
                T.node("Beverage", .todo("cup.and.saucer.fill"), fields: [T.number("mg-serving", "THC per Serving", unit: "mg")]),
                T.node("Tincture", .todo("eyedropper.full")),
                T.node("Topical", .todo("hand.raised.fill")),
                T.node("Capsule", .todo("capsule.portrait.fill")),
                // Equipment, not a product with a strain, potency or expiry date.
                T.node("Accessory", .todo("wrench.and.screwdriver.fill"), fields: [model, color, condition],
                       label: ["model", "brand"], inherits: [], [
                    T.node("Battery", fields: [serial, batteryCapacity, chemistry, rechargeable, connector, voltage]),
                    T.node("Grinder", fields: [size, material]),
                    T.node("Papers / Cones", fields: [size, material, T.number("count", "Count")]),
                    T.node("Pipe / Bong", fields: [size, material]),
                    T.node("Dab Rig / Torch", fields: [size, material]),
                    T.node("Storage", fields: [size, material]),
                ]),
            ]),
            T.node("Over-the-Counter", .todo("cross.case.fill"), fields: [activeIngredient, strength], [
                T.node("Pain Relief"), T.node("Allergy"), T.node("Cold & Flu"), T.node("Digestive"),
                T.node("Sleep Aid"), T.node("Skin Treatment"), T.node("Eye & Ear Care"),
            ]),
            T.node("Prescription", .todo("staroflife.fill"),
                   fields: [activeIngredient, strength, T.text("rx", "Rx Number"), T.text("doctor", "Prescriber")]),
            T.node("Vitamins & Supplements", .todo("leaf.arrow.triangle.circlepath"), fields: [strength], [
                T.node("Multivitamin"), T.node("Protein"), T.node("Pre-Workout"), T.node("Creatine"),
                T.node("Herbal"), T.node("Melatonin"),
            ]),
            T.node("First Aid", .todo("bandage.fill"), [
                T.node("Bandages"), T.node("Antiseptic"), T.node("Medical Device", fields: [model, serial]),
            ]),
            T.node("Nicotine & Tobacco", .todo("smoke.fill"), fields: [nicotineStrength, flavor], [
                T.node("Disposable Vape", fields: [puffs]), T.node("Pods"), T.node("E-Liquid"),
                T.node("Pouches"), T.node("Cigarettes"), T.node("Cigars"), T.node("Loose Tobacco"),
            ]),
            T.node("Kratom & Botanicals", .todo("leaf.circle.fill"), fields: [T.text("strain", "Strain / Vein")]),
        ]),

        // ── Food & Drink ────────────────────────────────────────────────────
        T.node("Food & Drink", .todo("fork.knife"), fields: [expires, netAmount, diet, allergens], [
            T.node("Snacks", .todo("takeoutbag.and.cup.and.straw.fill"), fields: [flavor, calories], [
                T.node("Chips"), T.node("Crackers"), T.node("Nuts & Seeds"), T.node("Jerky"),
                T.node("Bars"), T.node("Popcorn"), T.node("Cookies"),
            ]),
            T.node("Candy & Sweets", .todo("gift.fill"), fields: [flavor], [
                T.node("Chocolate"), T.node("Gummies"), T.node("Hard Candy"), T.node("Gum"),
            ]),
            T.node("Beverages", .todo("drop.fill"), fields: [flavor, calories], [
                T.node("Soda", .todo("sparkles"), fields: [caffeine]),
                T.node("Energy Drink", .todo("bolt.fill"), fields: [caffeine]),
                T.node("Water", .todo("drop.fill")),
                T.node("Juice", .todo("leaf.fill")),
                T.node("Coffee", .todo("cup.and.saucer.fill"), fields: [caffeine,
                    T.choice("roast", "Roast", [T.option("light", "Light"), T.option("medium", "Medium"), T.option("dark", "Dark")])]),
                T.node("Tea", .todo("cup.and.saucer.fill"), fields: [caffeine]),
                T.node("Sports Drink", .todo("figure.walk")),
                T.node("Milk & Alternatives", .todo("takeoutbag.and.cup.and.straw")),
            ]),
            T.node("Alcohol", .todo("drop.fill"), fields: [abv], [
                T.node("Beer", .todo("cup.and.saucer.fill"), fields: [T.text("style", "Style", "e.g. IPA, Lager")]),
                T.node("Wine", .todo("drop.fill"), fields: [T.text("varietal", "Varietal"), year,
                    T.choice("wine-type", "Type", badge: true, [
                        T.option("red", "Red", .todo("circle.fill"), tint: .red),
                        T.option("white", "White", .todo("circle.fill"), tint: .yellow),
                        T.option("rose", "Rosé", .todo("circle.fill"), tint: .pink),
                        T.option("sparkling", "Sparkling", .todo("sparkles"), tint: .mint),
                    ])]),
                T.node("Spirits", .todo("testtube.2"), [
                    T.node("Whiskey"), T.node("Vodka"), T.node("Rum"), T.node("Tequila"),
                    T.node("Gin"), T.node("Liqueur"),
                ]),
                T.node("Seltzer / Cider", .todo("sparkles")),
            ]),
            T.node("Pantry", .todo("square.stack.3d.up.fill"), [
                T.node("Canned Goods"), T.node("Pasta & Grains"), T.node("Baking"), T.node("Spices"),
                T.node("Condiments & Sauces"), T.node("Breakfast & Cereal"), T.node("Soup"),
            ]),
            T.node("Refrigerated", .todo("thermometer.snowflake"), [
                T.node("Dairy"), T.node("Eggs"), T.node("Deli"), T.node("Leftovers"),
            ]),
            T.node("Frozen", .todo("snowflake"), [
                T.node("Meals"), T.node("Vegetables"), T.node("Desserts"), T.node("Meat"),
            ]),
            T.node("Produce", .todo("leaf.fill"), [T.node("Fruit"), T.node("Vegetables"), T.node("Herbs")]),
            T.node("Meat & Seafood", .todo("tortoise.fill")),
            T.node("Bakery", .todo("gift")),
        ]),

        // ── Electronics ─────────────────────────────────────────────────────
        T.node("Electronics", .todo("bolt.fill"), fields: [model, serial, color, condition, purchased, warranty], [
            T.node("Phones", .todo("iphone"), fields: [capacity, T.text("carrier", "Carrier")]),
            T.node("Computers", .todo("desktopcomputer"), fields: [capacity, T.text("cpu", "Processor"), T.text("ram", "Memory")], [
                T.node("Laptop", .todo("laptopcomputer")), T.node("Desktop", .todo("desktopcomputer")),
                T.node("Tablet", .todo("ipad")), T.node("Server / NAS", .todo("server.rack")),
            ]),
            T.node("Components", .todo("cpu.fill"), [
                T.node("CPU"), T.node("GPU"), T.node("Memory"), T.node("Storage Drive"),
                T.node("Motherboard"), T.node("Power Supply"), T.node("Case / Cooling"),
            ]),
            T.node("Audio", .todo("headphones"), [
                T.node("Headphones"), T.node("Earbuds"), T.node("Speakers"), T.node("Microphones"),
                T.node("Amps & DACs"),
            ]),
            T.node("TV & Video", .todo("tv.fill"), [
                T.node("TV"), T.node("Monitor"), T.node("Projector"), T.node("Streaming Device"),
            ]),
            T.node("Cameras", .todo("camera.fill"), [
                T.node("Camera Body"), T.node("Lens"), T.node("Action Camera"), T.node("Drone"),
            ]),
            T.node("Gaming", .todo("gamecontroller.fill"), [
                T.node("Console"), T.node("Controller"), T.node("Game"), T.node("VR Headset"),
            ]),
            T.node("Wearables", .todo("applewatch"), [T.node("Smartwatch"), T.node("Fitness Tracker")]),
            T.node("Smart Home", .todo("homekit"), [
                T.node("Hub"), T.node("Smart Plug"), T.node("Smart Light"), T.node("Camera / Doorbell"),
                T.node("Thermostat"), T.node("Sensor"),
            ]),
            T.node("Networking", .todo("wifi"), [T.node("Router"), T.node("Switch"), T.node("Access Point")]),
            T.node("Peripherals", .todo("keyboard.fill"), [
                T.node("Keyboard"), T.node("Mouse / Trackpad"), T.node("Printer / Scanner"),
                T.node("Webcam"), T.node("Barcode Scanner"),
            ]),
            T.node("Cables & Chargers", .todo("cable.connector"), [
                T.node("Cable", fields: [connector, T.text("length", "Length", "e.g. 2 m")]), T.node("Charger", fields: [connector]),
                T.node("Power Bank", fields: [batteryCapacity, connector]), T.node("Adapter / Dock", fields: [connector]),
            ]),
            T.node("Batteries", .todo("battery.100"),
                   fields: [batterySize, batteryCapacity, chemistry, rechargeable, voltage]),
        ]),

        // ── Personal Care & Beauty ─────────────────────────────────────────
        T.node("Personal Care & Beauty", .todo("sparkles"), fields: [scent, netAmount, expires], [
            T.node("Skincare", .todo("drop.circle.fill"), [
                T.node("Cleanser"), T.node("Moisturizer"), T.node("Sunscreen"), T.node("Serum"),
            ]),
            T.node("Hair Care", .todo("comb.fill"), [T.node("Shampoo"), T.node("Conditioner"), T.node("Styling")]),
            T.node("Oral Care", .todo("mouth.fill"), [T.node("Toothpaste"), T.node("Toothbrush", fields: [model, color], inherits: []), T.node("Mouthwash"), T.node("Floss")]),
            T.node("Deodorant", .todo("wind")),
            T.node("Body & Bath", .todo("drop.fill"), [T.node("Body Wash"), T.node("Soap"), T.node("Lotion")]),
            T.node("Shaving", .todo("scissors")),
            T.node("Makeup", .todo("paintbrush.pointed.fill"), fields: [T.text("shade", "Shade")]),
            T.node("Fragrance", .todo("aqi.medium")),
            T.node("Nail Care", .todo("hand.point.up.fill")),
            T.node("Feminine Care", .todo("heart.circle.fill")),
        ]),

        // ── Household ───────────────────────────────────────────────────────
        T.node("Household", .todo("house.fill"), fields: [netAmount, location], [
            T.node("Cleaning", .todo("sparkles"), fields: [scent]),
            T.node("Laundry", .todo("tshirt"), fields: [scent]),
            T.node("Paper Goods", .todo("scroll.fill"), [T.node("Toilet Paper"), T.node("Paper Towels"), T.node("Tissues")]),
            // Furnishings have no net amount.
            T.node("Kitchenware", .todo("flame.fill"), inherits: ["location"], [
                T.node("Cookware", fields: [size, material]), T.node("Utensils"), T.node("Appliance", fields: [model, serial, warranty]), T.node("Dishes & Glasses"),
                T.node("Food Storage"),
            ]),
            T.node("Furniture", .todo("bed.double.fill"), fields: [material, color], inherits: ["location"]),
            T.node("Decor", .todo("photo.artframe"), inherits: ["location"]),
            T.node("Bedding & Linens", .todo("bed.double.fill"), fields: [size, material, color], inherits: ["location"]),
            T.node("Lighting", .todo("lightbulb.fill"), fields: [T.text("bulb", "Bulb Type", "e.g. A19 LED")], inherits: ["location"]),
            T.node("Storage & Organization", .todo("archivebox.fill"), fields: [size, material], inherits: ["location"]),
            T.node("Trash & Bags", .todo("trash.fill")),
        ]),

        // ── Tools & Hardware ────────────────────────────────────────────────
        T.node("Tools & Hardware", .todo("hammer.fill"), fields: [model, serial, condition, location], [
            T.node("Power Tools", .todo("bolt.circle.fill"), fields: [T.text("voltage", "Voltage / Battery", "e.g. 20V")]),
            T.node("Hand Tools", .todo("wrench.fill")),
            T.node("Measuring", .todo("ruler.fill")),
            T.node("Fasteners", .todo("screwdriver.fill"), fields: [size, T.number("qty-box", "Per Box")], inherits: ["location"]),
            T.node("Electrical", .todo("powerplug.fill")),
            T.node("Plumbing", .todo("drop.circle.fill")),
            T.node("Paint & Finishing", .todo("paintbrush.fill"), fields: [color, netAmount], inherits: ["location"]),
            T.node("Safety Gear", .todo("shield.lefthalf.filled")),
            T.node("Adhesives & Tape", .todo("bandage"), fields: [netAmount], inherits: ["location"]),
        ]),

        // ── Clothing & Accessories ──────────────────────────────────────────
        T.node("Clothing & Accessories", .todo("tshirt.fill"), fields: [size, color, material, condition], [
            T.node("Tops", .todo("tshirt.fill")),
            T.node("Bottoms", .todo("figure.walk")),
            T.node("Outerwear", .todo("cloud.snow.fill")),
            T.node("Footwear", .todo("figure.walk")),
            T.node("Activewear", .todo("figure.walk")),
            T.node("Sleepwear & Underwear", .todo("moon.zzz.fill")),
            T.node("Hats", .todo("graduationcap.fill")),
            T.node("Bags & Wallets", .todo("bag.fill")),
            T.node("Jewelry", .todo("crown.fill")),
            T.node("Watches", .todo("clock.fill"), fields: [model, serial]),
            T.node("Eyewear", .todo("eyeglasses")),
        ]),

        // ── Collectibles & Valuables ────────────────────────────────────────
        T.node("Collectibles & Valuables", .todo("crown.fill"), fields: [year, condition, T.text("grade", "Grade", "e.g. PSA 10"), T.number("appraised", "Appraised Value", unit: "$")], [
            T.node("Trading Cards", .todo("rectangle.portrait.on.rectangle.portrait.fill"), fields: [T.text("set", "Set"), T.text("card-no", "Card Number")]),
            T.node("Coins & Currency", .todo("dollarsign.circle.fill")),
            T.node("Stamps", .todo("envelope.fill")),
            T.node("Art", .todo("paintpalette.fill"), fields: [author]),
            T.node("Antiques", .todo("hourglass")),
            T.node("Memorabilia", .todo("star.circle.fill")),
            T.node("Figures & Toys", .todo("figure.stand")),
            T.node("Precious Metals", .todo("circle.hexagongrid.fill"), fields: [T.text("purity", "Purity", "e.g. .999"), T.text("metal-weight", "Weight", "e.g. 1 oz")]),
            T.node("Fine Jewelry", .todo("sparkle")),
        ]),

        // ── Books & Media ───────────────────────────────────────────────────
        T.node("Books & Media", .todo("books.vertical.fill"), fields: [author, year, condition], [
            T.node("Books", .todo("book.fill"), fields: [isbn]),
            T.node("Comics & Manga", .todo("text.book.closed.fill")),
            T.node("Magazines", .todo("newspaper.fill")),
            T.node("Movies & TV", .todo("film.fill"), fields: [T.choice("format", "Format", [
                T.option("dvd", "DVD"), T.option("bluray", "Blu-ray"), T.option("4k", "4K UHD"), T.option("vhs", "VHS")])]),
            T.node("Music", .todo("music.note"), fields: [T.choice("music-format", "Format", [
                T.option("vinyl", "Vinyl"), T.option("cd", "CD"), T.option("cassette", "Cassette")])]),
            T.node("Software", .todo("app.badge.fill"), fields: [T.text("license", "License Key")]),
        ]),

        // ── Office & School ─────────────────────────────────────────────────
        T.node("Office & School", .todo("paperclip"), fields: [], [
            T.node("Paper & Notebooks", .todo("doc.fill")),
            T.node("Writing", .todo("pencil")),
            T.node("Desk Supplies", .todo("paperclip.circle.fill")),
            T.node("Labels & Shipping", .todo("shippingbox.fill")),
            T.node("Ink & Toner", .todo("printer.fill")),
        ]),

        // ── Sports & Outdoors ───────────────────────────────────────────────
        T.node("Sports & Outdoors", .todo("bicycle"), fields: [size, condition], [
            T.node("Fitness", .todo("figure.walk.circle.fill")),
            T.node("Camping & Hiking", .todo("flame")),
            T.node("Cycling", .todo("bicycle")),
            T.node("Fishing", .todo("tortoise.fill")),
            T.node("Hunting", .todo("scope")),
            T.node("Team Sports", .todo("sportscourt.fill")),
            T.node("Water Sports", .todo("drop.circle")),
            T.node("Winter Sports", .todo("snowflake")),
        ]),

        // ── Toys & Games ────────────────────────────────────────────────────
        T.node("Toys & Games", .todo("puzzlepiece.fill"), fields: [T.text("ages", "Ages")], [
            T.node("Board Games", .todo("die.face.5.fill")),
            T.node("Card Games", .todo("suit.spade.fill")),
            T.node("Puzzles", .todo("puzzlepiece.extension.fill"), fields: [T.number("puzzle-pieces", "Pieces")]),
            T.node("Building Sets", .todo("cube.fill"), fields: [T.text("set-no", "Set Number")]),
            T.node("Action Figures & Dolls", .todo("figure.stand")),
            T.node("Plush", .todo("heart.fill")),
            T.node("RC & Models", .todo("airplane")),
        ]),

        // ── Automotive ──────────────────────────────────────────────────────
        T.node("Automotive", .todo("car.fill"), fields: [T.text("part-no", "Part Number"), T.text("fits", "Fits Vehicle")], [
            T.node("Parts", .todo("gearshape.2.fill")),
            T.node("Fluids & Oil", .todo("drop.fill"), fields: [netAmount]),
            T.node("Tires & Wheels", .todo("circle.circle.fill"), fields: [size]),
            T.node("Accessories", .todo("car.2.fill")),
            T.node("Tools & Diagnostics", .todo("wrench.fill")),
        ]),

        // ── Pets ────────────────────────────────────────────────────────────
        T.node("Pets", .todo("pawprint.fill"), fields: [T.text("pet", "For Pet"), expires], [
            T.node("Food & Treats", .todo("fork.knife"), fields: [flavor, netAmount]),
            T.node("Toys", .todo("circle.circle.fill"), inherits: ["pet"]),
            T.node("Health & Medicine", .todo("cross.case.fill"), fields: [strength]),
            T.node("Supplies & Bedding", .todo("bed.double.fill"), fields: [size], inherits: ["pet"]),
            T.node("Grooming", .todo("comb.fill")),
        ]),

        // ── Garden & Plants ─────────────────────────────────────────────────
        T.node("Garden & Plants", .todo("leaf.fill"), fields: [], [
            T.node("Live Plants", .todo("camera.macro"), fields: [T.text("species", "Species")]),
            T.node("Seeds", .todo("circle.grid.3x3.fill"), fields: [T.text("variety", "Variety"), expires]),
            T.node("Soil & Fertilizer", .todo("square.stack.3d.down.forward.fill"), fields: [netAmount]),
            T.node("Pots & Planters", .todo("cylinder.fill")),
            T.node("Garden Tools", .todo("hammer.fill")),
            T.node("Grow Equipment", .todo("lightbulb.fill")),
        ]),

        // ── Baby & Kids ─────────────────────────────────────────────────────
        T.node("Baby & Kids", .todo("person.2.fill"), fields: [size, expires], [
            T.node("Diapers & Wipes", .todo("circle.dotted")),
            T.node("Formula & Baby Food", .todo("drop"), fields: [netAmount, flavor], inherits: ["expires"]),
            T.node("Clothing", .todo("tshirt"), fields: [color], inherits: ["size"]),
            T.node("Gear", .todo("cart.fill")),
        ]),

        // ── Arts & Crafts ───────────────────────────────────────────────────
        T.node("Arts & Crafts", .todo("paintpalette.fill"), fields: [color], [
            T.node("Paint", .todo("paintbrush.fill")),
            T.node("Drawing", .todo("pencil.and.outline")),
            T.node("Yarn & Fabric", .todo("scissors")),
            T.node("Beads & Jewelry Making", .todo("circle.grid.cross.fill")),
            T.node("Paper Crafts", .todo("scissors.badge.ellipsis")),
            T.node("3D Printing", .todo("printer.dotmatrix.fill"), fields: [material, T.text("filament-weight", "Spool Weight")]),
        ]),

        // ── Musical Instruments ─────────────────────────────────────────────
        T.node("Musical Instruments", .todo("guitars.fill"), fields: [model, serial, condition], [
            T.node("Guitars & Bass", .todo("guitars.fill")),
            T.node("Keyboards & Pianos", .todo("pianokeys")),
            T.node("Drums & Percussion", .todo("music.quarternote.3")),
            T.node("Wind & Brass", .todo("wind")),
            T.node("Accessories & Parts", .todo("tuningfork")),
        ]),

        // ── Documents & IDs ─────────────────────────────────────────────────
        T.node("Documents & IDs", .todo("doc.text.fill"), fields: [T.text("doc-no", "Document Number"), expires], [
            T.node("Identification", .todo("person.text.rectangle.fill")),
            T.node("Financial", .todo("banknote.fill")),
            T.node("Legal", .todo("building.columns.fill")),
            T.node("Medical Records", .todo("heart.text.square.fill")),
            T.node("Warranties & Receipts", .todo("doc.plaintext.fill")),
            T.node("Photos", .todo("photo.fill"), inherits: []),
        ]),

        // ── Other ───────────────────────────────────────────────────────────
        T.node("Other", .todo("shippingbox.fill"), fields: [location, condition]),
    ]
}
