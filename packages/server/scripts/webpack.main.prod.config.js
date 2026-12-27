const { merge } = require('webpack-merge');
const TerserPlugin = require('terser-webpack-plugin');

const baseConfig = require('./webpack.main.config');

module.exports = merge(baseConfig, {
    mode: 'production',
    optimization: {
        minimizer: [
            new TerserPlugin({
                terserOptions: {
                    // TypeORM tells entities & migrations apart by their class name. Entities with
                    // decorators can be compiled to functions, so those names have to be kept as well.
                    keep_classnames: true,
                    keep_fnames: true
                }
            })
        ]
    }
});
