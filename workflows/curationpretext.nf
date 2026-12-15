/*
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
    IMPORT LOCAL MODULES/SUBWORKFLOWS
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
*/

// NF-CORE SUBWORKFLOWS
include { FASTA_CLEAN_FAIDX                                 } from '../subworkflows/nf-core/fasta_clean_faidx/main'

// LOCAL MODULES
include { PRETEXT_GRAPH as PRETEXT_INGEST_SNDRD             } from '../modules/local/pretext/graph/main'
include { PRETEXT_GRAPH as PRETEXT_INGEST_HIRES             } from '../modules/local/pretext/graph/main'
include { PRETEXT_GRAPH as PRETEXT_INGEST_ULTRA             } from '../modules/local/pretext/graph/main'

// LOCAL SUBWORKFLOWS

// SANGER-TOL SUBWORKFLOWS
include { CRAM_MAP_ILLUMINA_HIC                             } from '../subworkflows/sanger-tol/cram_map_illumina_hic/main'
include { PRETEXT_ACCESSORY_FILES                           } from '../subworkflows/sanger-tol/pretext_accessory_files/main'
include { PAIRS_CREATE_CONTACT_MAPS as CREATE_MAPS_STDRD    } from '../subworkflows/sanger-tol/pairs_create_contact_maps/main'
include { PAIRS_CREATE_CONTACT_MAPS as CREATE_MAPS_HIRES    } from '../subworkflows/sanger-tol/pairs_create_contact_maps/main'
include { PAIRS_CREATE_CONTACT_MAPS as CREATE_MAPS_ULTRA    } from '../subworkflows/sanger-tol/pairs_create_contact_maps/main'

// SANGER-TOL MODULES
include { PRETEXTANNOTATE                                   } from '../modules/sanger-tol/pretextannotate/main'

// NF-CORE MODULES
include { SAMTOOLS_FLAGSTAT                                 } from '../modules/nf-core/samtools/flagstat/main'
include { SAMTOOLS_INDEX                                    } from '../modules/nf-core/samtools/index/main'

// FUNCTION IMPORTS
include { paramsSummaryMap                                  } from 'plugin/nf-schema'
include { paramsSummaryMultiqc                              } from '../subworkflows/nf-core/utils_nfcore_pipeline'
include { softwareVersionsToYAML                            } from '../subworkflows/nf-core/utils_nfcore_pipeline'
include { methodsDescriptionText                            } from '../subworkflows/local/utils_nfcore_curationpretext_pipeline'
/*
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
    RUN MAIN WORKFLOW
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
*/

workflow CURATIONPRETEXT {
    take:
    ch_reference
    ch_reads
    ch_cram_reads
    ch_mapped_bam
    ch_snapshot_order
    val_snapshot_generation
    val_snapshot_annotate
    val_juicer_generation
    val_teloseq
    val_selected_aligner
    val_run_gap
    val_run_telomere
    val_run_repeats
    val_run_coverage
    val_run_busco
    val_run_pebble
    val_run_hires
    val_run_ultra
    val_no_tracks
    val_split_telomere
    val_cram_chunk_size
    val_replace_dots
    val_track_indexes
    val_mapping_statistics
    outdir

    main:

    def ch_versions     = channel.empty()

    //
    // LOGIC: AN EARLY CRASH
    //
    if (workflow.profile.tokenize(',').intersect(['conda', 'mamba']).size() >= 1) {
        error "CURATIONPRETEXT does not support Conda due to the modules for FIND_TELOMERE and PRETEXTGRAPH. Please use Docker / Singularity instead.\nThis is planned to be fixed in a future update."
    }

    //
    // SUBWORKFLOW: UNZIP FASTA, UPPERCASE SEQUENCE,
    //              CLEAN HEADER (optional) AND GENERATE INDEX
    //
    FASTA_CLEAN_FAIDX (
        ch_reference,
        val_replace_dots,
        true,               // We always want the .sizes file
        false               // We don't need the .dict file
    )


    //
    // LOGIC: IN SOME CASES THE USER MAY NOT NEED ALL OR A SELECT GROUP OF
    //          ACCESSORY FILES SO WE HAVE AN OPTION TO TURN THEM OFF
    //
    full_list = [
        "No Tracks": val_no_tracks,
        "gap track": val_run_gap,
        "telomere track": val_run_telomere,
        "split telomere track": params.split_telomere,
        "repeats track": val_run_repeats,
        "coverage track": val_run_coverage,
        "busco track": val_run_busco,
        "pebble track": val_run_pebble
    ]


    log.info "ACCESSORY TRACK OPTIONS: $full_list"

    if (val_no_tracks) {
        gaps_file       = channel.empty()
        cove_file       = channel.empty()
        telo_file       = channel.empty()
        rept_file       = channel.empty()
        _busc_file       = channel.empty()
        _pebb_file       = channel.empty()

    } else {
        //
        // SUBWORKFLOW: GENERATE SUPPLEMENTARY FILES FOR PRETEXT INGESTION
        //
        PRETEXT_ACCESSORY_FILES (
            FASTA_CLEAN_FAIDX.out.reference.map{ meta, file -> tuple([id: meta.id], file) },
            FASTA_CLEAN_FAIDX.out.sizes,
            ch_reads,
            FASTA_CLEAN_FAIDX.out.reference.map{ meta, _file -> tuple([id: meta.id], meta.telomereseq) },
            val_run_telomere,
            val_run_gap,
            val_run_coverage,
            val_run_repeats,
            val_run_busco,
            val_run_pebble,
            val_track_indexes
        )

        gaps_file       = PRETEXT_ACCESSORY_FILES.out.gap_file.map{ _meta, file -> file }.ifEmpty{ [] }
        cove_file       = PRETEXT_ACCESSORY_FILES.out.coverage_file.map{ _meta, file -> file }.ifEmpty{ [] }
        rept_file       = PRETEXT_ACCESSORY_FILES.out.repeat_file.map{ _meta, file -> file }.ifEmpty{ [] }
        telo_file       = PRETEXT_ACCESSORY_FILES.out.telo_windows.map{ _meta, file -> file }.collect().ifEmpty{ [] }
    }


    //
    // SUBWORKFLOW: MAP CRAM IF READS NOT ALREADY MAPPED
    //
    CRAM_MAP_ILLUMINA_HIC (
        FASTA_CLEAN_FAIDX.out.reference,
        ch_cram_reads,
        val_selected_aligner,
        val_cram_chunk_size
    )

    mapped_bam          = ch_mapped_bam.mix( CRAM_MAP_ILLUMINA_HIC.out.bam )


    //
    // MODULE: IF A PRE-MAPPED BAM HAS BEEN PROVIDED THEN INDEX IT
    //
    SAMTOOLS_INDEX (
        ch_mapped_bam
    )
    mapped_bam_bai      = SAMTOOLS_INDEX.out.index.mix( CRAM_MAP_ILLUMINA_HIC.out.bam_index )


    //
    // MODULE: SAMTOOLS FLAGSTAT TO COLLECT SOME MAPPING STATISTICS
    //
    mapped_bam_input      = mapped_bam.combine(mapped_bam_bai, by: 0)

    SAMTOOLS_FLAGSTAT (
        mapped_bam_input.filter { _meta, _bam, _csi -> val_mapping_statistics }
    )


    //
    // LOGIC: IF params.snapshot_order IS PROVIDED, USE IT TO ORDER SNAPSHOTS
    //        OTHERWISE, THE MODULE SHOULD STILL RUN WITHOUT ORDERING AND
    //        PRODUCE AN EMPTY CHANNEL. ONLY NEEDED FOR STDRD
    //
    ch_snapshot_custom_order = FASTA_CLEAN_FAIDX.out.reference
        .combine(ch_snapshot_order)
        .map { meta, _fasta, order_file -> [meta, order_file] }


    //
    // SUBWORKFLOW: MAP THE PRETEXT FILE AND TAKE SNAPSHOT
    //              STNDRD IS THE ONLY VARIANT WE ARE ANNOTATING WITH OTHER PARAMS
    //              DUE TO HOW RESOURCE INTENSIVE THEY SNAPSHOT IS WITH HIGHER RESOLUTION
    //              AND WE ONLY NEED 1 JUICER MAP
    //
    for_mapping = mapped_bam
        .combine(FASTA_CLEAN_FAIDX.out.sizes, by: 0)

    // Turn off the tools which need pairs files
    CREATE_MAPS_STDRD (
        for_mapping.map { meta, bam, _sizes -> tuple(meta, bam) },
        for_mapping.map { meta, _bam, sizes -> tuple(meta, sizes) },
        ch_snapshot_custom_order,
        true,                       // Pretext generation, always true
        val_snapshot_generation,
        false,  //true,                      // cooler map generation, which we won't be using
        false,  //val_juicer_generation,      // Juicer generation, optional need for genomenotes
        []                          // Cooler cload parameters
    )


    //
    // MODULE: ANNOTATE THE PRETEXT SNAPSHOT FILE WITH SCAFFOLD NAMES AND SIZES
    //
    filtered_sizes = FASTA_CLEAN_FAIDX.out.sizes.filter { _meta, _file -> val_snapshot_annotate }

    filtered_sizes.map { _meta, _file ->
        log.warn "Annotation currently relies on the original FASTA sizes file generated as part of this pipeline!"
        log.warn "This means that if you've supplied a custom order for the snapshot, the annotation will be wrong!"
        log.warn "The custom order would have to have the same sames as the fasta after cleaning!"
    }

    PRETEXTANNOTATE(
        filtered_sizes,
        CREATE_MAPS_STDRD.out.pretext_png
    )


    //
    // SUBWORKFLOW: MAP THE PRETEXT FILE
    //
    CREATE_MAPS_HIRES (
        mapped_bam.filter{ val_run_hires },
        [[:],[]],
        channel.of([[:],[]]),
        true,
        false,
        false,
        false,
        []
    )

    //
    // SUBWORKFLOW: MAP THE PRETEXT FILE
    //              IF val_run_ultra IS "true" CALCULATE WHETHER THE REF IS > 4GB AND MAP ULTRA
    //              IF val_run_ultra IS "force" MAP ULTRA
    //
    def ultra_input     = mapped_bam
        .combine(FASTA_CLEAN_FAIDX.out.reference)
        .filter { _mapped_meta, _bam, _ref_meta, ref_fasta ->
            val_run_ultra == "force" || (val_run_ultra == "yes" && ref_fasta.size() > 4.GB)
        }
        .map { mapped_meta, bam, _ref_meta, _ref_fasta ->
            [mapped_meta, bam]
        }

    CREATE_MAPS_ULTRA (
        ultra_input,
        [[:],[]],
        channel.of([[:],[]]),
        true,
        false,
        false,
        false,
        []
    )


    //
    // MODULE: INGEST ACCESSORY FILES INTO PRETEXT BY DEFAULT
    //          - ADAPTED FROM TREEVAL
    //
    PRETEXT_INGEST_SNDRD (
        CREATE_MAPS_STDRD.out.pretext.filter { !val_no_tracks },
        gaps_file,
        cove_file,
        telo_file,
        rept_file,
        val_split_telomere
    )


    //
    // MODULE: INGEST ACCESSORY FILES INTO PRETEXT BY DEFAULT
    //          - ADAPTED FROM TREEVAL
    //
    PRETEXT_INGEST_HIRES (
        CREATE_MAPS_HIRES.out.pretext.filter { !val_no_tracks },
        gaps_file,
        cove_file,
        telo_file,
        rept_file,
        val_split_telomere
    )


    //
    // MODULE: INGEST ACCESSORY FILES INTO PRETEXT BY DEFAULT
    //          - ADAPTED FROM TREEVAL
    //
    PRETEXT_INGEST_ULTRA (
        CREATE_MAPS_ULTRA.out.pretext.filter { !val_no_tracks },
        gaps_file,
        cove_file,
        telo_file,
        rept_file,
        val_split_telomere
    )


    //
    // Collate and save software versions
    //
    def topic_versions = channel.topic("versions")
        .distinct()
        .branch { entry ->
            versions_file: entry instanceof Path
            versions_tuple: true
        }

    def topic_versions_string = topic_versions.versions_tuple
        .map { process, tool, version ->
            [ process[process.lastIndexOf(':')+1..-1], "  ${tool}: ${version}" ]
        }
        .groupTuple(by:0)
        .map { process, tool_versions ->
            tool_versions.unique().sort()
            "${process}:\n${tool_versions.join('\n')}"
        }

    def ch_collated_versions = softwareVersionsToYAML(ch_versions.mix(topic_versions.versions_file))
        .mix(topic_versions_string)
        .collectFile(
            storeDir: "${outdir}/pipeline_info",
            name:  'curationpretext_software_'  + 'versions.yml',
            sort: true,
            newLine: true
        )

    emit:
    telomere_file            = telo_file
    gap_file                 = gaps_file
    coverage_file            = cove_file
    repeat_file              = rept_file
    flagstats                = SAMTOOLS_FLAGSTAT.out.flagstat
    pretext_png              = CREATE_MAPS_STDRD.out.pretext_png
    pretext_annotated_png    = PRETEXTANNOTATE.out.png
    pretext_annotated_gif    = PRETEXTANNOTATE.out.gif
    pretext_annotated_tif    = PRETEXTANNOTATE.out.tif
    pretext_standard         = CREATE_MAPS_STDRD.out.pretext
    pretext_hires            = CREATE_MAPS_HIRES.out.pretext
    pretext_ultra            = CREATE_MAPS_ULTRA.out.pretext
    hic_file                 = CREATE_MAPS_STDRD.out.hic
    pretext_standard_tracked = PRETEXT_INGEST_SNDRD.out.pretext
    pretext_hires_tracked    = PRETEXT_INGEST_HIRES.out.pretext
    pretext_ultra_tracked    = PRETEXT_INGEST_ULTRA.out.pretext

    versions                 = ch_versions                 // channel: [ path(versions.yml) ]
}

/*
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
    THE END
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
*/
