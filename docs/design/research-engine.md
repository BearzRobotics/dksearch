# Design: a research engine that knows what kind of document it has

Given by the owner on 2026-12-27. It is a proposal: none of it is built, and it was written without reading dksearch's code. Two figures in the original (the medical evidence hierarchy and the document structure) did not survive as pictures, and only their text is here. The roadmap says when.

I think this needs to become a foundational part of dksearch's indexing architecture rather than a feature specific to theology.

What you're building is essentially a domain-aware research engine. It needs to understand not only what a document says, but what kind of document it is, who produced it, what authority it carries, when it was applicable, and how it relates to other documents.

A medical textbook, a Supreme Court dissent, a Catholic encyclical, a Vedic hymn and an experimental physics paper cannot all be evaluated using the same criteria for authority.

However, they can share a common bibliographic and classification system.

## 1. Universal document classification

I would give every indexed document a common metadata structure, with additional domain-specific metadata where appropriate.

### Universal metadata fields

| Field | Purpose |
|---|---|
| Document ID | Permanent internal identifier |
| Work ID | Connects editions of the same work |
| Title | Published title |
| Original title | Title in original language |
| Author | Individual or collective author |
| Translator | Identifies translated works |
| Editor | Identifies editorial contributions |
| Publisher | Publishing organization |
| Institution | Issuing institution |
| Composition date | When the work originated |
| Publication date | When this edition was published |
| Revision date | Most recent revision |
| Language | Language of this document |
| Original language | Language of the original work |
| Geographic origin | Where the work originated |
| Domain | Religion, law, medicine, etc. |
| Subjects | Multiple hierarchical subject tags |
| Document type | Scripture, textbook, statute, etc. |
| Source role | Primary, secondary or tertiary, relative to the research question |
| Provenance | Where the document came from |
| License | Copyright and usage conditions |
| Identifiers | ISBN, DOI, case citation, etc. |
| Integrity | File hash and extraction quality |
| Classification confidence | Confidence in assigned metadata |
| Verification status | Human-reviewed or automatically classified |

A document should be allowed to belong to multiple domains. Aristotle's De Anima, for example, could belong to philosophy, psychology, history and the history of biology.

## 2. Religion and theology

The biggest mistake would be to design the religious classification system around Christianity and then force every other religion into it.

Not every religion has a centralized teaching authority, a fixed scriptural canon, a clergy, or even a formal written tradition.

### Universal religious source types

| Classification | Description |
|---|---|
| Sacred scripture | Texts recognized as sacred by a tradition |
| Revealed texts | Works regarded as divinely revealed |
| Oral tradition | Transmitted teachings, narratives and practices |
| Canonical literature | Texts belonging to a recognized canon |
| Noncanonical literature | Religious works outside a particular canon |
| Mythological narratives | Accounts of gods, origins and sacred events |
| Cosmological texts | Accounts of the universe and its structure |
| Liturgical texts | Public worship and ritual |
| Ritual manuals | Instructions for religious ceremonies |
| Devotional literature | Prayers, hymns and personal devotion |
| Mystical literature | Spiritual experiences and contemplative teachings |
| Religious law | Religious legal and moral obligations |
| Institutional decrees | Official decisions of religious institutions |
| Conciliar documents | Decisions of religious assemblies |
| Confessional documents | Formal statements of belief |
| Catechetical literature | Systematic religious instruction |
| Theological treatises | Developed theological arguments |
| Philosophical treatises | Metaphysics, ethics and religious philosophy |
| Scriptural commentary | Interpretation of sacred texts |
| Hagiography | Accounts of holy or exemplary persons |
| Religious biography | Biographical religious literature |
| Polemical literature | Arguments against competing beliefs |
| Apologetic literature | Defense of religious beliefs |
| Folklore | Traditional narratives and customs |
| Archaeological evidence | Material evidence of religious practices |
| Ethnographic records | Observations of living religious cultures |
| Historical reconstruction | Attempts to reconstruct earlier traditions |
| Modern religious revival | Contemporary reconstruction or development |
| Comparative religion | Comparative academic analysis |
| Religious history | Historical development of religions |

Religious tradition hierarchy

I would maintain an extensible tradition registry, separate from document types.

 Religion and belief traditions

Abrahamic

Christianity, Judaism, Islam, Samaritanism, Baháʼí, Druze

South Asian

Hindu traditions, Vedic religion, Buddhism, Jainism, Sikhism

East Asian

Daoism, Confucianism, Shinto, Chinese and Korean folk traditions

Ancient European

Germanic, Norse, Celtic, Greek, Roman, Baltic, Slavic

Ancient Near Eastern

Egyptian, Mesopotamian, Canaanite, Anatolian

Iranian

Zoroastrianism, Manichaeism, historical Iranian traditions

Indigenous traditions

Specific North and South American, African, Australian, Arctic and Oceanic peoples

Modern religious movements

Heathenry, Wicca, modern Druidry, reconstructionist movements

Esoteric traditions

Hermeticism, Gnosticism, Theosophy, Western esotericism

Nonreligious worldviews

Atheism, agnosticism, secular humanism

This is a navigational hierarchy, not a claim that every tradition fits exclusively within one branch. Relationships between traditions should support multiple parents and historical connections.

Tradition-specific classifications

### Christianity

| Source type | Examples |
|---|---|
| Sacred Scripture | Old and New Testaments |
| Conciliar documents | Nicaea, Chalcedon, Trent |
| Magisterial documents | Encyclicals, apostolic constitutions |
| Patristic writings | Augustine, Chrysostom, Irenaeus |
| Scholastic theology | Aquinas, Bonaventure, Scotus |
| Confessional documents | Augsburg and Westminster confessions |
| Catechisms | Roman Catechism, Baltimore Catechism |
| Canon law | Codes, canons, decretals |
| Liturgical books | Roman Missal, Byzantine service books |
| Monastic rules | Rule of St. Benedict |
| Apocrypha | Noncanonical gospels and acts |

### Judaism

| Source type | Examples |
|---|---|
| Written Torah | Pentateuch |
| Biblical canon | Tanakh |
| Rabbinic literature | Mishnah, Talmud |
| Scriptural interpretation | Midrash |
| Religious law | Mishneh Torah, Shulchan Aruch |
| Responsa | Rabbinic legal responses |
| Mystical literature | Zohar |
| Liturgy | Siddur, Machzor |
| Philosophical theology | Guide for the Perplexed |
| Historical literature | Josephus |

### Islam

| Source type | Examples |
|---|---|
| Sacred scripture | Quran |
| Hadith collections | Sahih al-Bukhari, al-Kafi |
| Quranic commentary | Tafsir |
| Jurisprudence | Fiqh |
| Legal methodology | Usul al-fiqh |
| Legal opinions | Fatwas |
| Systematic theology | Kalam |
| Creed | Aqidah literature |
| Prophetic biography | Sira |
| Mystical literature | Sufi writings |

Hadith authentication, legal schools and Sunni/Shia distinctions should have their own metadata.

### Hindu and Vedic traditions

| Source type | Examples |
|---|---|
| Shruti | Vedas, Upanishads |
| Samhitas | Rigveda, Samaveda, Yajurveda, Atharvaveda |
| Brahmanas | Vedic ritual explanations |
| Aranyakas | Forest treatises |
| Smriti | Traditional remembered literature |
| Itihasa | Mahabharata, Ramayana |
| Puranas | Vishnu Purana, Shiva Purana |
| Dharma literature | Dharmasutras, Dharmashastras |
| Philosophical sutras | Yoga Sutras, Brahma Sutras |
| Agamas and Tantras | Ritual and theological texts |
| Commentaries | Shankara, Ramanuja, Madhva |
| Devotional literature | Bhakti poetry and hymns |

The system must distinguish Vedic religion, later Hindu developments, philosophical schools and individual devotional traditions without assuming they are interchangeable.

### Buddhism

| Source type | Examples |
|---|---|
| Discourses | Suttas and sutras |
| Monastic discipline | Vinaya |
| Systematic teachings | Abhidharma |
| Canonical collections | Pali, Chinese and Tibetan canons |
| Philosophical treatises | Nagarjuna's writings |
| Commentaries | Buddhaghosa |
| Tantric literature | Vajrayana tantras |
| Meditation manuals | Visuddhimagga |
| Traditional narratives | Jataka tales |

Germanic, Norse and other European pagan traditions

This is particularly important for your pagan book collection because historical evidence and modern religious reconstruction can easily become conflated.

| Source type | Examples |
|---|---|
| Mythological poetry | Poetic Edda |
| Mythological compilations | Prose Edda |
| Heroic literature | Beowulf, Volsunga Saga |
| Historical sagas | Icelandic sagas |
| Contemporary external accounts | Tacitus' Germania |
| Medieval historical accounts | Gesta Danorum |
| Inscriptions | Runic inscriptions |
| Archaeological reports | Burial sites, temples, artifacts |
| Linguistic reconstruction | Historical Germanic linguistics |
| Comparative mythology | Indo-European mythology studies |
| Folklore collections | Regional legends and customs |
| Modern reconstruction | Contemporary Heathen literature |
| Modern ritual manuals | Contemporary Ásatrú practices |
| Academic interpretation | Historical religious scholarship |

Similar classifications would apply to Celtic, Baltic, Slavic, Greek and Roman religions.

However, dksearch should distinguish a medieval Christian author's account of pagan beliefs from archaeological evidence, contemporary testimony and modern reconstructionist interpretation.

### Indigenous religious traditions

| Source type | Description |
|---|---|
| Community-authorized teachings | Material published or approved by the community |
| Oral histories | Recorded historical and religious accounts |
| Creation narratives | Traditional accounts of origins |
| Ceremonial literature | Descriptions of ceremonies |
| Traditional ecological knowledge | Relationships between people, land and nature |
| Community language records | Indigenous-language religious material |
| Ethnographic accounts | Records produced by outside researchers |
| Missionary accounts | Records produced by missionaries |
| Colonial historical records | Historical accounts from colonial institutions |
| Archaeological studies | Material historical evidence |
| Contemporary community writings | Modern accounts of living traditions |

Indigenous traditions should be classified by specific people, nation, community and language whenever possible, rather than treating Native American or African religion as a single religion.

Metadata should also accommodate community-specific access restrictions and cultural protocols. A publicly accessible document is not necessarily culturally appropriate for unrestricted reproduction.

Religious authority metadata

Every religious document could carry the following additional information:

| Field | Example |
|---|---|
| Tradition | Christianity |
| Branch | Catholicism |
| School | Thomism |
| Issuing authority | Council of Trent |
| Canonical status | Recognized, disputed, noncanonical |
| Authority type | Conciliar, scriptural, scholarly |
| Recognition scope | Communities recognizing its authority |
| Historical period | Counter-Reformation |
| Internal or external perspective | Internal |
| Religious status | Historical, living, reconstructed |
| Transmission method | Written, oral, archaeological |
| Interpretation school | Scholastic |
| Cultural access restrictions | Community-defined restrictions |

Authority must always be relative to a tradition. The Quran, Vedas, Bible and Buddhist canons cannot meaningfully be placed on one universal religious authority scale.

## 3. Law and jurisprudence

Law needs a particularly sophisticated classification system because a document can be authentic, correctly cited and completely irrelevant to the applicable jurisdiction or date.

### Legal source classifications

| Classification | Examples |
|---|---|
| Constitutions | US Constitution, Michigan Constitution |
| Constitutional amendments | Bill of Rights |
| Treaties | International agreements |
| Statutes | Acts of Congress, state legislation |
| Codified law | United States Code, Michigan Compiled Laws |
| Administrative regulations | Code of Federal Regulations |
| Executive orders | Presidential and gubernatorial orders |
| Local ordinances | Municipal and county laws |
| Court majority opinions | Controlling judicial decisions |
| Plurality opinions | Decisions without majority reasoning |
| Concurring opinions | Separate supporting opinions |
| Dissenting opinions | Judicial disagreement |
| Court orders | Injunctions and procedural orders |
| Administrative decisions | Agency adjudications |
| Court rules | Federal Rules of Civil Procedure |
| Legislative history | Committee reports and debates |
| Proposed legislation | Bills not yet enacted |
| Attorney general opinions | Official legal interpretations |
| Legal briefs | Arguments submitted by litigants |
| Restatements of law | American Law Institute publications |
| Model legislation | Uniform Commercial Code model text |
| Legal treatises | Blackstone's Commentaries |
| Legal encyclopedias | Corpus Juris Secundum |
| Law journals | Academic legal scholarship |
| Legal dictionaries | Black's Law Dictionary |
| Historical legal codes | Code of Hammurabi, Justinian's Code |
| Religious legal systems | Canon law, Halakha, Islamic jurisprudence |
| Customary law | Recognized traditional legal practices |

### Legal-specific metadata

| Field | Example |
|---|---|
| Legal system | Common law |
| Jurisdiction | United States / Michigan |
| Government level | State |
| Issuing body | Michigan Supreme Court |
| Court hierarchy | State court of last resort |
| Case name | Parties to litigation |
| Docket number | Official case identifier |
| Reporter citation | Published legal citation |
| Decision date | Date decided |
| Effective date | Date law becomes operative |
| Expiration date | Sunset provision |
| Opinion type | Majority, concurrence, dissent |
| Publication status | Published, unpublished |
| Precedential status | Binding, persuasive, nonprecedential |
| Current legal status | Active, repealed, amended, overruled |
| Subsequent treatment | Distinguished, followed, reversed |
| Subject area | Criminal law |
| Procedural posture | Appeal, trial, motion |
| Referenced authorities | Other cases and statutes |

Legal authority relationships

Rather than assigning a static authority number to every legal document, dksearch should evaluate authority relative to the question.

For example, a Michigan Supreme Court decision interpreting Michigan law may be controlling in Michigan courts, while a California Supreme Court decision interpreting a similar California statute may only be persuasive.

A dissenting opinion might be extremely relevant to historical research while having no binding precedential authority.

The retrieval system should understand relationships such as:

- Overrules
- Reverses
- Affirms
- Distinguishes
- Interprets
- Amends
- Repeals
- Supersedes
- Codifies
- Cites
- Conflicts with
- Implements
This would also complement the citation engine you've been developing for your legal corpus. It could eventually generate a historical chain of legal authorities rather than merely retrieving isolated cases.

One important limitation: dksearch cannot reliably declare that a case remains good law unless its indexed collection includes sufficiently complete and current subsequent legal treatment.

## 4. Medicine and health sciences

Medical literature introduces another problem: the quality of evidence, its age, the patient population and the intended clinical application.

A medical book from 1890 could be an excellent historical source and a terrible source for modern treatment recommendations.

### Medical source classifications

| Classification | Description |
|---|---|
| Clinical practice guidelines | Evidence-informed treatment recommendations |
| Systematic reviews | Structured synthesis of existing studies |
| Meta-analyses | Statistical combination of study results |
| Randomized controlled trials | Controlled intervention studies |
| Nonrandomized intervention studies | Intervention studies without random assignment |
| Cohort studies | Observational studies of populations |
| Case-control studies | Comparisons of cases and controls |
| Cross-sectional studies | Population observations at a given time |
| Diagnostic accuracy studies | Evaluation of diagnostic tests |
| Case series | Reports involving multiple patients |
| Case reports | Individual clinical observations |
| Pharmacological studies | Drug effects and mechanisms |
| Toxicology studies | Harmful effects of substances |
| Animal studies | Preclinical animal research |
| In vitro studies | Laboratory research outside living organisms |
| Medical textbooks | Established educational literature |
| Anatomy atlases | Anatomical reference material |
| Drug monographs | Medication-specific reference information |
| Regulatory documents | FDA approvals, warnings and labeling |
| Public health reports | Population-level health information |
| Expert consensus | Collective professional recommendations |
| Medical editorials | Professional opinion |
| Historical medical literature | Earlier medical knowledge and practices |
| Traditional medicine | Ayurveda, traditional Chinese medicine, etc. |
| Ethnobotanical literature | Traditional uses of plants |
| Medical ethics | Ethical principles and analysis |
| Patient information | Public-facing medical education |

Medical evidence hierarchy

Illustrative evidence hierarchy for treatment efficacy

Study design alone does not establish reliability. Risk of bias, study quality, consistency and applicability must also be considered.

This hierarchy is illustrative, not universal. Questions about prognosis, diagnosis, rare adverse effects and treatment efficacy require different kinds of evidence.

### Medical-specific metadata

| Field | Purpose |
|---|---|
| Medical specialty | Cardiology, neurology, etc. |
| Condition | Disease or health condition |
| Intervention | Treatment being investigated |
| Comparator | Control or alternative treatment |
| Outcome | Measured clinical outcome |
| Study design | RCT, cohort, case report, etc. |
| Sample size | Number of participants |
| Population | Demographic and clinical characteristics |
| Species | Human, animal, laboratory |
| Evidence certainty | Assessed certainty of findings |
| Risk of bias | Methodological limitations |
| Peer review status | Reviewed, preprint, unknown |
| Regulatory status | Approved, withdrawn, investigational |
| Guideline status | Current, superseded, withdrawn |
| Retraction status | Active, corrected, retracted |
| Funding source | Research funding |
| Conflicts of interest | Disclosed competing interests |
| DOI / PMID | Standard research identifiers |

I would also distinguish traditional medical claims from demonstrated clinical efficacy. An Ayurvedic text can be authoritative evidence of historical Ayurvedic practice without establishing that a particular treatment is medically effective.

That distinction is essential for a library containing both historical and contemporary medical literature.

## 5. Science and scientific research

Science should have its own classification system, with medicine inheriting many of its research-related fields.

### Scientific source classifications

| Classification | Description |
|---|---|
| Original research | Publication of new findings |
| Experimental research | Controlled scientific experiments |
| Observational research | Observations of natural phenomena |
| Theoretical research | Development of scientific theories |
| Mathematical modeling | Formal models of physical systems |
| Computational research | Simulation and computational analysis |
| Replication studies | Attempts to reproduce findings |
| Systematic reviews | Structured literature reviews |
| Meta-analyses | Combined statistical analysis |
| Review articles | Summaries of existing research |
| Scientific datasets | Published observational or experimental data |
| Laboratory notebooks | Original research records |
| Experimental protocols | Methods and procedures |
| Technical reports | Research and engineering reports |
| Conference proceedings | Conference research publications |
| Preprints | Research before formal peer review |
| Scientific textbooks | Educational scientific literature |
| Scientific monographs | Extended specialist works |
| Standards | Scientific and technical specifications |
| Consensus reports | Assessments by scientific organizations |
| Hypothesis papers | Proposed scientific explanations |
| Negative results | Research not supporting a hypothesis |
| Corrections | Amendments to published research |
| Retraction notices | Withdrawal of published findings |
| Historical scientific literature | Earlier scientific theories and observations |
| Popular science | General-audience scientific explanation |

### Scientific subject hierarchy

| Major discipline | Subdisciplines |
|---|---|
| Physics | Mechanics, optics, thermodynamics, quantum physics |
| Chemistry | Organic, inorganic, analytical, physical |
| Biology | Genetics, microbiology, zoology, botany |
| Earth sciences | Geology, meteorology, oceanography |
| Astronomy | Astrophysics, cosmology, planetary science |
| Environmental science | Ecology, conservation, climate science |
| Materials science | Metallurgy, polymers, semiconductors |
| Neuroscience | Cognitive, cellular, computational |
| Agricultural science | Soil science, agronomy, horticulture |
| Engineering | Mechanical, electrical, civil, chemical |
| Computer science | Algorithms, operating systems, networking |
| Mathematics | Algebra, geometry, analysis, statistics |
| Formal logic | Propositional, predicate, modal, mathematical logic |

### Scientific-specific metadata

| Field | Purpose |
|---|---|
| Research discipline | Scientific field |
| Research method | Experimental, observational, theoretical |
| Hypothesis | Proposed explanation |
| Peer review status | Publication review status |
| Dataset availability | Whether original data is available |
| Code availability | Whether research software is available |
| Reproducibility status | Independent reproduction information |
| Replication status | Supporting or conflicting replications |
| Measurement uncertainty | Reported uncertainty |
| Statistical methods | Methods used in analysis |
| Research limitations | Stated methodological limitations |
| Scientific consensus | Sourced assessment of acceptance |
| Funding | Research funding |
| Publication status | Preprint, published, corrected, retracted |
| DOI | Persistent identifier |

Scientific consensus should not be determined simply by counting how many documents in your library support a position. Your collection might contain hundreds of historical books supporting an obsolete theory.

## 6. Mathematics and formal logic

Mathematics deserves a separate profile because its standard of evidence differs significantly from experimental science.

| Classification | Examples |
|---|---|
| Definitions | Formal definitions of mathematical objects |
| Axioms | Euclidean axioms, ZFC |
| Theorems | Proven mathematical propositions |
| Proofs | Formal or informal demonstrations |
| Lemmas | Supporting mathematical results |
| Corollaries | Consequences of established results |
| Conjectures | Unproven propositions |
| Counterexamples | Disproof by example |
| Formal systems | Predicate logic, type theory |
| Proof certificates | Machine-verifiable proofs |
| Mathematical tables | Numerical reference tables |
| Research papers | Original mathematical research |
| Mathematical treatises | Euclid's Elements |
| Textbooks | Educational mathematical works |
| Problem collections | Exercises and unsolved problems |
| Historical mathematics | Historical methods and notation |

Additional metadata should include the axiom system, assumptions, notation, proof status, dependencies, formal verification status and known counterexamples.

A theorem proven under one set of axioms should not automatically be assumed valid under every formal system.

## 7. Computer science and software engineering

Given the amount of software development you do, I would make this another first-class domain.

| Classification | Examples |
|---|---|
| Formal specifications | POSIX, language specifications |
| Technical standards | ISO, IEEE, IETF standards |
| Protocol specifications | HTTP, TCP, DNS, 9P |
| File format specifications | PDF, ELF, EPUB |
| ABI specifications | System V ABI |
| API documentation | Library and operating system APIs |
| Hardware documentation | Processor reference manuals |
| Datasheets | Microcontroller specifications |
| Source code | Software implementations |
| Reference implementations | Implementations demonstrating a specification |
| Manual pages | Unix manpages |
| Programming textbooks | Language and algorithm books |
| Technical tutorials | Instructional material |
| Design documents | Architecture proposals |
| Research papers | Computer science research |
| Security advisories | CVE and vendor advisories |
| Bug reports | Issue tracker records |
| Patch discussions | Proposed software corrections |
| Release notes | Version-specific changes |
| Change logs | Historical changes |
| Compatibility reports | Platform support information |
| Benchmarks | Performance measurements |
| Best-practice guides | Recommended implementation approaches |

Additional fields would include software version, architecture, operating system, ABI, compiler version, dependency versions, specification revision, deprecation status and implementation status.

For example, if you asked dksearch how to implement something in Zig, it should distinguish documentation for the version you're using from an older tutorial that relies on removed APIs.

Similarly, it should distinguish what the PDF specification requires from what an individual PDF library happens to implement.

## 8. History, archaeology and anthropology

| Classification | Examples |
|---|---|
| Contemporary records | Documents produced during an event |
| Eyewitness accounts | Firsthand observations |
| Personal correspondence | Historical letters |
| Diaries | Personal historical records |
| Government archives | Official historical records |
| Census records | Population information |
| Historical maps | Geographic records |
| Inscriptions | Epigraphic evidence |
| Archaeological reports | Excavation findings |
| Material artifacts | Physical historical evidence |
| Oral histories | Recorded historical testimony |
| Chronicles | Historical narrative records |
| Biographies | Accounts of individuals |
| Historiography | Study of historical interpretation |
| Ethnographic studies | Cultural observations |
| Historical reconstructions | Evidence-based reconstruction |
| Historical fiction | Fiction set in historical contexts |
| Propaganda | Persuasive historical material |
| Historical scholarship | Modern historical analysis |

Important metadata includes the date of the described event, date of recording, author's relationship to the event, archaeological context, translation history, disputed attribution and known perspective.

## 9. Philosophy and ethics

| Classification | Examples |
|---|---|
| Original philosophical works | Plato, Aristotle, Kant |
| Philosophical dialogues | Republic |
| Systematic treatises | Metaphysics |
| Ethical treatises | Nicomachean Ethics |
| Political philosophy | Leviathan |
| Natural law treatises | Thomistic natural law |
| Epistemological works | Theories of knowledge |
| Metaphysical works | Theories of being |
| Philosophical commentary | Commentaries on Aristotle |
| Critiques | Arguments against philosophical positions |
| Thought experiments | Hypothetical philosophical analysis |
| Philosophical correspondence | Letters between philosophers |
| Comparative philosophy | Comparisons across traditions |
| Academic scholarship | Contemporary philosophical research |
| Introductory literature | Aristotle for Everyone |

The system should distinguish philosophical schools, premises, conclusions, objections and responses. It should be able to present competing arguments without arbitrarily resolving philosophical disagreements.

## 10. Other domains worth accommodating

I wouldn't limit the architecture to the above subjects. The classification registry should be extensible without requiring a new database schema for every field of human knowledge.

| Domain | Specialized source types |
|---|---|
| Economics | Economic models, empirical studies, economic statistics |
| Political science | Party platforms, policy papers, political theory |
| Sociology | Surveys, demographic studies, social theory |
| Psychology | Clinical studies, psychometric tests, theoretical works |
| Education | Curricula, pedagogical research, textbooks |
| Linguistics | Grammars, dictionaries, language corpora |
| Calendrical studies | Calendar tables, astronomical calculations, calendar reforms |
| Geography | Maps, gazetteers, geographic surveys |
| Engineering | Design standards, test reports, technical drawings |
| Agriculture | Growing guides, field trials, soil surveys |
| Botany and mycology | Field guides, taxonomic descriptions, identification keys |
| Literature | Novels, poetry, literary criticism |
| Art | Original works, art criticism, catalogs |
| Music | Scores, recordings, music theory |
| Martial arts | Training manuals, lineage records, competition rules |
| Finance | Financial statements, regulatory filings, market research |
| Military history | Historical records, military doctrine, campaign histories |
| Craftsmanship | Workshop manuals, construction standards, trade references |
| General reference | Encyclopedias, dictionaries, bibliographies |

## 11. Proposed dksearch architecture

I would make the classification system configurable through TOML profiles instead of hardcoding all these classifications into the engine.

Something along these lines:

```text
dksearch/
├── schemas/
│   ├── document.toml
│   ├── work.toml
│   ├── edition.toml
│   ├── passage.toml
│   ├── claim.toml
│   ├── authority.toml
│   └── relationship.toml
│
├── classifications/
│   ├── universal.toml
│   ├── religion/
│   │   ├── profile.toml
│   │   ├── christianity.toml
│   │   ├── judaism.toml
│   │   ├── islam.toml
│   │   ├── hinduism.toml
│   │   ├── buddhism.toml
│   │   ├── germanic.toml
│   │   ├── indigenous.toml
│   │   └── ...
│   ├── law/
│   │   ├── profile.toml
│   │   ├── jurisdictions.toml
│   │   └── legal-systems.toml
│   ├── medicine/
│   │   ├── profile.toml
│   │   ├── evidence.toml
│   │   └── specialties.toml
│   ├── science/
│   ├── mathematics/
│   ├── computer-science/
│   ├── philosophy/
│   ├── history/
│   └── ...
│
├── retrieval/
│   ├── general.toml
│   ├── historical.toml
│   ├── comparative.toml
│   ├── legal.toml
│   ├── clinical.toml
│   └── scientific.toml
│
└── evaluation/
    ├── citation-tests/
    ├── classification-tests/
    ├── authority-tests/
    ├── contradiction-tests/
    └── retrieval-tests/
```

This is a proposed architecture, not an assessment of dksearch's existing source code.

Example religious document metadata

```toml
schema_version = 1

[document]
id = "council-trent-session-13-en"
work_id = "council-trent-session-13"
title = "Council of Trent, Session XIII"
domains = ["religion", "history", "law"]
source_type = "conciliar_document"
language = "en"
original_language = "la"
composition_date = "1551-10-11"
subjects = [
    "eucharist",
    "real_presence",
    "transubstantiation",
    "sacraments"
]

[religion]
traditions = ["christianity.catholicism"]
authority_type = "ecumenical_council"
issuing_authority = "Council of Trent"
recognition_scope = ["catholic_church"]
perspective = "internal"

[classification]
method = "manual"
confidence = 1.0
review_status = "verified"
```

Example historical pagan document metadata

```toml
schema_version = 1

[document]
id = "prose-edda-edition-001"
work_id = "prose-edda"
title = "The Prose Edda"
author = "Snorri Sturluson"
domains = ["religion", "history", "literature"]
source_type = "mythological_compilation"
original_language = "non"
subjects = [
    "norse_mythology",
    "cosmology",
    "germanic_religion"
]

[religion]
traditions = ["germanic.norse"]
historical_period = "medieval"
perspective = "historically_mediated"
authority_type = "literary_historical"
transmission = ["oral_tradition", "written"]

[classification]
method = "manual"
review_status = "verified"
```

Notice that neither document has a universal authority score. Their authority depends on what the user is researching.

## 12. Classify passages, not just books

This may be one of the most important architectural decisions.

In your screenshot, dksearch retrieves an apocryphal narrative from an Ante-Nicene Fathers volume. That volume contains numerous independent works with different authors, origins and historical significance.

Classifying the entire PDF as patristic_authority would be misleading.

Hierarchical document structure

Physical document — PDF anthology

Ante-Nicene Fathers, Volume VIIIIndividual work

Independent text with its own attribution and classificationChapter or section

Title, location and historical contextRetrieved passage

Exact text, page number and offsetsIndividual claim

Supported, contradicted or insufficiently supported

Another independent work

Different author, classification and authority

This applies equally to:

- A legal case containing majority, concurring and dissenting opinions.
- A scientific journal containing multiple independent studies.
- A religious anthology containing canonical and noncanonical texts.
- A medical textbook containing quotations from obsolete research.
- A philosophy book presenting arguments it subsequently refutes.
- An edited collection containing modern editorial footnotes alongside ancient texts.
Metadata should be inherited from parent objects but overridable at the appropriate level.

## 13. Context-aware retrieval modes

Your existing Answer from: all sources control could eventually become considerably more powerful.

Here is an interactive mockup of how I would approach it.

Research settings

Research domainReligion and theologyResearch approachBalanced research

Prefer primary sources

Prefer applicable authoritative sources

Compare competing positions

Trace historical development

Included source classifications[x] Sacred texts

[x] Institutional teachings

[x] Historical sources

[x] Theological scholarship

[x] Allow separately labeled model knowledge

[x] Identify contradictory sources

[x] Verify individual claims against passages

[x] Include historical and superseded documents

Generated retrieval configurationdomain = "religion"

    mode = "balanced"
    allow_model_knowledge = true
    identify_conflicts = true
    verify_claims = true
    include_historical = true
    source_types = ["Sacred texts", "Institutional teachings", "Historical sources", "Theological scholarship"]
The engine could also infer an appropriate research profile automatically, while allowing the user to override it.

## 14. Source ranking

I would avoid using a single vector similarity score as the final ranking mechanism.

Instead, the ranking engine should consider several independent dimensions.

| Ranking dimension | Question |
|---|---|
| Semantic relevance | Does the passage address the question? |
| Lexical relevance | Does it contain the relevant terminology? |
| Source authority | Is it authoritative within the requested context? |
| Evidence quality | How well does it establish the claim? |
| Applicability | Does it apply to this jurisdiction, population or tradition? |
| Temporal relevance | Is it appropriate for the requested period? |
| Provenance | Can the source be authenticated? |
| Extraction quality | Is the extracted text reliable? |
| Directness | Is it original evidence or someone quoting it? |
| Source independence | Are multiple documents merely repeating one source? |
| Citation support | Does the passage actually establish the generated claim? |

Weights should vary according to the research profile.

For example:

| Dimension | Legal research | Historical research | Clinical research |
|---|---|---|---|
| Jurisdiction | Critical | Contextual | Sometimes relevant |
| Recency | Often critical | Question-dependent | Often important |
| Primary evidence | Important | Critical | Question-dependent |
| Institutional authority | Critical | Contextual | Important |
| Study quality | Usually N/A | Contextual | Critical |
| Historical provenance | Important | Critical | Important |

I would not hardcode numerical weights until you have a suitable evaluation corpus.

## 15. Citation and claim verification

Your existing color-coded citation interface provides a very good foundation for this.

The next logical development would be to classify the relationship between a generated claim and its cited evidence.

Illustrative citation verification resultsDirectly supported

The Council of Nicaea took place in AD 325.The cited passage explicitly establishes the claim.

Partially supported

All early Christians understood the Eucharist identically.

The cited passage supports one author's position, not the universal conclusion.

Contradicted or misattributed

The Athanasian Creed was promulgated at Nicaea.

The claim is historically incorrect.

Model knowledge

No supporting passage has been retrieved from the indexed collection.

Internally, I would support these claim relationships:

directly_supports

partially_supports

indirectly_supports

contradicts

qualifies

provides_context

quotes_another_source

insufficient_evidence

unverified

A model-generated verification result should itself have a confidence and verification method. It is not proof that a citation is correct.

## 16. Knowledge relationships

Eventually, dksearch could maintain a lightweight knowledge graph alongside its full-text and vector indexes.

Illustrative concept relationships. Each connection can lead to specific passages and claims, rather than merely entire documents.

Universal relationship types could include:

| Relationship | Meaning |
|---|---|
| cites | References another work |
| quotes | Reproduces another source |
| translates | Translates an original work |
| edition_of | Alternative edition |
| commentary_on | Interprets another work |
| responds_to | Answers another author's argument |
| supports | Provides supporting evidence |
| contradicts | Provides conflicting evidence |
| supersedes | Replaces an earlier document |
| corrects | Corrects earlier material |
| replicates | Reproduces research |
| derived_from | Develops from another source |
| implements | Implements a specification |
| defines | Establishes a definition |
| disputes | Challenges a position |
| part_of | Belongs to a larger work |
| recognized_by | Recognized by an institution or tradition |

Domain-specific relationships could extend this registry.

## 17. Existing standards worth incorporating

There is no reason to reinvent every bibliographic convention. I would build dksearch's internal schema to accommodate mappings to established standards.

| Standard | Application |
|---|---|
| Dublin Core | General bibliographic metadata |
| MARC 21 | Library catalog records |
| MODS | Bibliographic metadata |
| BIBFRAME | Linked bibliographic information |
| SKOS | Hierarchical subject classifications |
| PROV-O | Information provenance |
| CSL | Citation formatting |
| BibTeX | Academic bibliography interchange |
| TEI | Structured historical and literary texts |
| JATS | Scientific journal articles |
| MeSH | Medical subject classification |
| ICD | Disease classification |
| SNOMED CT | Clinical terminology, subject to licensing |
| GRADE | Medical evidence certainty assessment |
| Akoma Ntoso | Structured legal documents |
| ELI | European legislation identifiers |
| ECLI | European case law identifiers |
| MSC | Mathematics Subject Classification |
| ACM CCS | Computer science classification |
| SPDX | Software licensing metadata |
| Traditional Knowledge Labels | Indigenous cultural provenance and protocols |

These should be interoperability targets, not necessarily mandatory dependencies. Some have licensing or access requirements.

## 18. Implementation roadmap

I would implement this before spending too much time refining the model's answer-generation prompts.

| Phase | Implementation |
|---|---|
| 1 | Universal metadata schema |
| 2 | Extensible TOML classification registry |
| 3 | Work, edition, document and passage hierarchy |
| 4 | Domain-specific metadata profiles |
| 5 | Manual and automatic document classification |
| 6 | Metadata-aware hybrid retrieval |
| 7 | Research modes and source filtering |
| 8 | Context-specific authority evaluation |
| 9 | Claim-level citation verification |
| 10 | Contradiction detection |
| 11 | Document relationship graph |
| 12 | Historical and comparative research |
| 13 | Bibliographic import and export |
| 14 | Comprehensive research evaluation suite |

Automatic classification should support confidence scores, an unknown status and persistent manual overrides. You don't want to manually classify tens of thousands of books, but you also don't want an AI classifier silently inventing their bibliographic information.

Existing directory paths can serve as initial classification hints without becoming the authoritative metadata.

Where I think dksearch could ultimately go

With the library you're assembling, I would design dksearch around five distinct capabilities:

Digital library

Catalog, organize, classify and preserve documents and editions.

Search engine

Full-text, semantic, bibliographic and metadata-based retrieval.

Research assistant

Generate explanations, comparisons and historical analyses from the collection.

Knowledge engine

Understand relationships between authors, documents, concepts and claims.

Evidence verification engine

Help users establish whether sources actually support generated conclusions.

The fundamental design principle should be:

Relevance is not authority. Authority is not accuracy. Accuracy is not applicability. And a citation is not proof that a claim is supported.

All five need to be represented independently.

I would turn this into a proper architectural specification for Claude before implementing it. Given your usual project structure, I would include the AI development instructions, formal metadata schemas, TOML classification registries, retrieval requirements, database migration considerations and evaluation test cases in a downloadable ZIP.

## 19. Published journals in every field

The medical and scientific profiles apply to journals in all disciplines, law reviews and theology, philosophy and history journals included.

| Source | What it offers |
|---|---|
| PubMed | Citations and abstracts for biomedical literature |
| PMC Open Access Subset, Europe PMC | Full text of open biomedical articles |
| arXiv, bioRxiv, medRxiv | Preprints: physics, mathematics, computing, biology, medicine |
| PLOS and other open-access publishers | Peer-reviewed full text |
| DOAJ | A directory of open-access journals in all fields |
| OpenAlex, Crossref | Metadata, citation links and identifiers across publishers |
| CORE | Open-access papers gathered from repositories |

Each one's terms, access method and size are to be checked before a downloader is written for it.

- Only what its licence lets us copy is downloaded. A paywalled article is indexed only if the owner adds their own copy.
- The licence is kept for each article, not for each journal.
- A preprint is marked as one, and joined to the published version when there is a DOI for it.
- Retractions and corrections are followed, and shown on the result and under the answer.
- JATS is read where offered, so that sections, references and authors are not guessed from a PDF.


## 20. Bulk import and cross-references for journals

Asked for by the owner on 2026-12-27.

- **Bulk import.** PubMed's yearly baseline and its update files, and the PMC and Europe PMC open-access sets, are read as they are published: many articles to a file, streamed, never unpacked whole. An import that stops continues where it was. Updates replace records and deletions remove them. The download page shows the size before anything is fetched.
- **Cross-references.** Each article keeps its PMID, PMCID and DOI, and its reference list. A reference to an article that is indexed is a link, in both directions ("cites", "cited by"). One that is not indexed keeps its identifier, so that it joins up when the article arrives. Retraction and correction notices are joined to what they correct.

## 21. Review: what is built first, and what is corrected

The proposal is larger than should be built at once. Agreed with the owner on 2026-12-27:

1. Split anthologies into their separate works.
2. A few fields: work, author, date, language, tradition or jurisdiction, document type, primary or secondary, and whether a person checked it.
3. Fill them from folder and file names, with the owner's corrections kept; "unknown" otherwise.
4. Filter search and answers by them.
5. Measure with a few dozen of the owner's questions before anything cleverer.

Vectors should also go into backups before days are spent making them.

Cautions: most of the listed fields would stay empty; checking every claim and finding contradictions with a local model would be slow and often wrong, and its "confidence" says little. In the Hindu table, Samhitas, Brahmanas and Aranyakas are parts of Shruti, not kinds beside it.

Also wanted, from the owner's notes: recognising identical documents and editions of a work; restricting by subject, denomination, jurisdiction or period; following references between books; primary against secondary sources; a dashboard of pending, indexed, failed and partly processed files; saying when the collection cannot answer; and moving an index without reprocessing.
