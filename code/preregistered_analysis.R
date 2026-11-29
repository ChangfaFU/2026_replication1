# Run from any directory: Rscript --vanilla /path/to/code/preregistered_analysis.R [nsim]
# Keep power_analysis.R next to this script, with the HBSC CSV and WHO CSV in data/.
# nsim is the number of simulated data sets per scenario (default 1000).
# In RStudio: source("code/preregistered_analysis.R"); run_preregistered_analysis()
# The script prints aggregate results and does not write participant data.

prereg_command_file <- sub("^--file=", "", grep("^--file=", commandArgs(FALSE), value = TRUE))
hbsc_preprocessing <- local({
  source_paths <- unlist(lapply(rev(sys.frames()), function(frame) {
    path <- get0("ofile", envir = frame, inherits = FALSE)
    if (is.character(path)) path else NULL
  }), use.names = FALSE)
  editor_path <- if (requireNamespace("rstudioapi", quietly = TRUE) &&
                    rstudioapi::isAvailable()) {
    tryCatch(rstudioapi::getSourceEditorContext()$path, error = function(e) character())
  }
  paths <- c(source_paths, prereg_command_file, editor_path)
  paths <- paths[!is.na(paths) & nzchar(paths) & file.exists(paths) & !dir.exists(paths)]
  directories <- unique(c(dirname(paths), "code", "."))
  candidates <- file.path(directories, "power_analysis.R")
  candidates <- candidates[file.exists(candidates) & !dir.exists(candidates)]
  if (!length(candidates)) {
    stop("Cannot find power_analysis.R. Keep it beside preregistered_analysis.R ",
         "and source the script from its saved file or open the project root.", call. = FALSE)
  }
  preprocessing <- new.env(parent = parent.env(environment()))
  source(candidates[1L], local = preprocessing)
  preprocessing
})

model_diagnostics <- function(model) {
  convergence <- model@optinfo$conv
  messages <- convergence$lme4$messages
  messages <- messages[!grepl("boundary.*singular", messages)]
  list(converged = !length(messages) && !any(convergence$opt != 0),
       singular = lme4::isSingular(model),
       messages = messages)
}

wald_table <- function(model) {
  estimate <- lme4::fixef(model)
  se <- sqrt(diag(as.matrix(vcov(model))))
  z <- estimate / se
  data.frame(term = names(estimate), estimate = unname(estimate),
             se = unname(se), z = unname(z),
             lower_95 = unname(estimate - qnorm(.975) * se),
             upper_95 = unname(estimate + qnorm(.975) * se),
             p_two_sided = unname(2 * pnorm(-abs(z))))
}

fit_preregistered_models <- function(data) {
  formula <- fai ~ receiving_standard + origin_standard + age_z * girl +
    fas_quintile + bmi_z + generation15 + one_native_parent +
    (1 | receiving) + (1 | origin)
  interaction_formula <- update(formula, . ~ . +
    receiving_standard:generation15 + origin_standard:generation15)
  control <- lme4::lmerControl(optimizer = "bobyqa", optCtrl = list(maxfun = 100000))
  list(model1 = lme4::lmer(formula, data = data, REML = FALSE, control = control,
                          na.action = na.fail),
       model2 = lme4::lmer(interaction_formula, data = data, REML = FALSE,
                          control = control, na.action = na.fail))
}

simulate_preregistered_power <- function(model, nsim, seed, alpha) {
  # Kern et al. Table 4, Model 1. The published origin variance rounds to zero.
  # The intercept can be set to zero because inference is invariant to a constant shift.
  betas <- c("(Intercept)" = 0, receiving_standard = .71, origin_standard = .17,
             age_z = -.03, girl = .34, "age_z:girl" = .11, fas_quintile = .01,
             bmi_z = -.29, generation15 = -.01, one_native_parent = .06)
  variance <- c(receiving = .002, origin = 0, residual = .595)
  focal <- c("receiving_standard", "origin_standard")
  X <- lme4::getME(model, "X")
  groups <- lme4::getME(model, "flist")
  stopifnot(setequal(names(betas), colnames(X)),
            setequal(names(groups), c("receiving", "origin")))
  RNGkind("Mersenne-Twister", "Inversion", "Rejection")
  set.seed(seed)

  do.call(rbind, lapply(c(.75, 1), function(fraction) {
    beta <- betas
    beta[focal] <- fraction * beta[focal]
    mean_fai <- drop(X %*% beta[colnames(X)])
    detections <- matrix(NA, nrow = nsim, ncol = length(focal),
                         dimnames = list(NULL, focal))
    singular <- rep(NA, nsim)
    for (i in seq_len(nsim)) {
      y <- mean_fai +
        rnorm(nlevels(groups$receiving), sd = sqrt(variance["receiving"]))[groups$receiving] +
        rnorm(nlevels(groups$origin), sd = sqrt(variance["origin"]))[groups$origin] +
        rnorm(nrow(X), sd = sqrt(variance["residual"]))
      fitted <- tryCatch(suppressWarnings(suppressMessages(lme4::refit(model, y))),
                         error = function(e) NULL)
      if (is.null(fitted) || !model_diagnostics(fitted)$converged) next
      estimates <- tryCatch(wald_table(fitted), error = function(e) NULL)
      if (is.null(estimates)) next
      estimates <- estimates[match(focal, estimates$term), ]
      if (any(!is.finite(estimates$z))) next
      # Count positive estimates significant by the same two-tailed test as Model 1.
      detections[i, ] <- estimates$estimate > 0 & estimates$p_two_sided < alpha
      singular[i] <- lme4::isSingular(fitted)
    }
    valid <- sum(!is.na(singular))
    if (!valid) stop("No usable fits for simulated fraction ", fraction)
    hits <- colSums(detections, na.rm = TRUE)
    mc_interval <- vapply(hits, function(h) binom.test(h, valid)$conf.int, numeric(2))
    data.frame(term = focal, original_beta_fraction = fraction, beta = unname(beta[focal]),
               attempted = nsim, usable = valid, failed = nsim - valid,
               singular = sum(singular, na.rm = TRUE), detections = unname(hits),
               power = unname(hits / valid), mc_lower_95 = unname(mc_interval[1, ]),
               mc_upper_95 = unname(mc_interval[2, ]))
  }))
}

run_preregistered_analysis <- function(data_path = NULL, reference_path = NULL,
                                        nsim = 1000L, seed = 20261128L) {
  if (!requireNamespace("lme4", quietly = TRUE)) stop("Install the R package lme4.")
  if (length(nsim) != 1L || !is.finite(nsim) || nsim < 1 || nsim != floor(nsim))
    stop("nsim must be a positive integer.")
  alpha <- .05
  prep <- hbsc_preprocessing$preprocess_hbsc2018(data_path, reference_path, return_data = TRUE)
  models <- fit_preregistered_models(prep$data)
  diagnostics <- lapply(models, model_diagnostics)
  tables <- lapply(models, wald_table)
  benchmark <- hbsc_preprocessing$calculate_hbsc_power(
    prep$N, prep$k, original_df = 8124 - 9 - 1, alpha = alpha)

  print(prep$source)
  print(prep$sample_flow, row.names = FALSE)
  print(prep$covariate_missingness)
  cat("Survey units:", prep$survey_units, " Receiving groups:", prep$receiving_countries,
      " Origin groups:", prep$origin_countries, "\n")
  print(prep$generations)
  for (name in names(models)) {
    cat("\n", name, "\n", sep = "")
    print(tables[[name]], row.names = FALSE, digits = 8)
    print(as.data.frame(lme4::VarCorr(models[[name]])), row.names = FALSE)
    print(diagnostics[[name]])
  }
  cat("\nStandard RPHB power benchmark (partial-r scenarios)\n")
  hbsc_preprocessing$print_hbsc_power(benchmark)
  if (!diagnostics$model1$converged) stop("Model 1 did not converge. See diagnostics above.")
  cat("\nSimulating crossed-model power with", nsim, "replications per scenario, seed", seed, "\n")
  simulation <- simulate_preregistered_power(models$model1, nsim, seed, alpha)
  print(simulation, row.names = FALSE)
  print(sessionInfo())
  invisible(list(sample = prep[setdiff(names(prep), "data")], models = models,
                 wald = tables, diagnostics = diagnostics,
                 benchmark = benchmark, simulation = simulation))
}

if (sys.nframe() == 0L && length(prereg_command_file)) {
  args <- commandArgs(trailingOnly = TRUE)
  if (length(args) > 1L) stop("Usage: Rscript preregistered_analysis.R [nsim]")
  run_preregistered_analysis(nsim = if (length(args)) as.numeric(args[1]) else 1000L)
}
