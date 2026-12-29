//! The orders of service the booklet templates lay out (docs/decisions/0130): the parts in order, with no translated
//! texts, many of which are in copyright. `#` begins a section, `*` is a rubric (printed red), and any other line is a
//! part to be filled in under its own heading. Check each against the book your church uses.

pub const latin_mass =
    \\#Mass of the Catechumens
    \\*On Sundays the Asperges (in Eastertide the Vidi aquam) comes first.
    \\Prayers at the Foot of the Altar
    \\Introit
    \\Kyrie
    \\Gloria
    \\Collect
    \\Epistle
    \\Gradual and Alleluia, or Tract
    \\*A Sequence follows on the days that have one.
    \\Gospel
    \\Homily
    \\Credo
    \\#Mass of the Faithful
    \\Offertory
    \\Offertory Prayers and Lavabo
    \\Secret
    \\Preface
    \\Sanctus
    \\Canon
    \\Pater Noster
    \\Agnus Dei
    \\Communion
    \\Communion Antiphon
    \\Postcommunion
    \\Ite, missa est
    \\Placeat tibi
    \\Blessing
    \\Last Gospel
;

pub const roman_mass =
    \\#Introductory Rites
    \\Entrance Chant
    \\Greeting
    \\Penitential Act and Kyrie
    \\Gloria
    \\Collect
    \\#Liturgy of the Word
    \\First Reading
    \\Responsorial Psalm
    \\Second Reading
    \\Gospel Acclamation
    \\Gospel
    \\Homily
    \\Creed
    \\Universal Prayer
    \\#Liturgy of the Eucharist
    \\Preparation of the Gifts
    \\Prayer over the Offerings
    \\Preface and Sanctus
    \\Eucharistic Prayer
    \\The Lord's Prayer
    \\Sign of Peace
    \\Agnus Dei
    \\Communion
    \\Prayer after Communion
    \\#Concluding Rites
    \\Blessing and Dismissal
;

pub const roman_vespers =
    \\#Vespers
    \\Deus, in adiutorium
    \\*Each psalm is sung between its antiphon.
    \\First Antiphon and Psalm
    \\Second Antiphon and Psalm
    \\Third Antiphon and Psalm
    \\Fourth Antiphon and Psalm
    \\Fifth Antiphon and Psalm
    \\Little Chapter
    \\Hymn
    \\Versicle and Response
    \\Magnificat with its Antiphon
    \\Collect
    \\Benedicamus Domino
    \\Antiphon of Our Lady
;

pub const evensong =
    \\#Evening Prayer
    \\Sentences of Scripture
    \\Exhortation
    \\General Confession
    \\Absolution
    \\The Lord's Prayer
    \\Versicles and Responses
    \\Psalms
    \\First Lesson
    \\Magnificat, or Cantate Domino
    \\Second Lesson
    \\Nunc dimittis, or Deus misereatur
    \\The Apostles' Creed
    \\Lesser Litany, Lord's Prayer and Suffrages
    \\Collect of the Day
    \\Collect for Peace
    \\Collect for Aid against all Perils
    \\*What follows is in the 1662 book and later, not in the earlier ones.
    \\*In quires and places where they sing, here followeth the Anthem.
    \\Anthem
    \\Prayers
    \\Prayer of St. Chrysostom
    \\The Grace
;

pub const divine_liturgy =
    \\#Liturgy of the Catechumens
    \\Blessed is the Kingdom
    \\Great Litany
    \\First Antiphon
    \\Little Litany
    \\Second Antiphon and Only-begotten Son
    \\Little Litany
    \\Third Antiphon, or the Beatitudes
    \\Little Entrance
    \\Troparia and Kontakia
    \\Trisagion
    \\Prokeimenon
    \\Epistle
    \\Alleluia
    \\Gospel
    \\Homily
    \\Litany of Fervent Supplication
    \\Litany of the Catechumens
    \\#Liturgy of the Faithful
    \\Litanies of the Faithful
    \\Cherubic Hymn and Great Entrance
    \\Litany of Supplication
    \\Kiss of Peace
    \\The Creed
    \\Anaphora
    \\Hymn to the Theotokos
    \\Litany before the Lord's Prayer
    \\The Lord's Prayer
    \\Elevation: Holy Things for the Holy
    \\Communion Hymn
    \\Communion
    \\Thanksgiving
    \\Prayer behind the Ambon
    \\Blessed be the Name of the Lord
    \\Psalm 34 (33)
    \\Dismissal
;

pub const great_vespers =
    \\#Great Vespers
    \\Blessing and Come, let us worship
    \\Psalm 103 (104)
    \\Great Litany
    \\Kathisma: Blessed is the man
    \\Little Litany
    \\Lord, I have cried, with its stichera
    \\Entrance
    \\O Gladsome Light
    \\Prokeimenon
    \\*On feasts the readings follow.
    \\Readings
    \\Litany of Fervent Supplication
    \\Vouchsafe, O Lord
    \\Litany of Supplication
    \\Prayer at the Bowing of Heads
    \\*On feasts the Litiya follows.
    \\Litiya
    \\Aposticha
    \\Song of Simeon
    \\Trisagion and Our Father
    \\Troparia
    \\*At a vigil the loaves are blessed here.
    \\Blessed be the Name, and Psalm 34 (33)
    \\Dismissal
;
